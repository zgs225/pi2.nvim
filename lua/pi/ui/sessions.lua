--- Sessions overview (:PiSessions) — a live list of all active pi sessions.
---
--- One shared scratch buffer lists every active session (one per Neovim tab)
--- with its display name and status (busy / compacting / idle / attention).
--- The buffer is global: each tab that opens the list gets its own window on
--- the same buffer, so content and highlights are shared and a single redraw
--- updates every view at once. Window geometry is per-tab.
---
--- Updates are event-driven: the session manager and the attention module
--- call request_refresh() on lifecycle transitions. Redraws are coalesced via
--- vim.schedule and only run while a list window is visible.

local M = {}

local Config = require("pi.config")
local Ft = require("pi.filetypes")
local Highlights = require("pi.ui.highlights")
local ChildFilter = require("pi.subsessions.sessions_list")
local Workspace = require("pi.ui.workspace")
local TabOrder = require("pi.sessions.tab_order")
local Ansi = require("pi.ui.chat.ansi")

local ns = vim.api.nvim_create_namespace("pi-sessions-list")

---@param text any
---@return string
local function sanitize_text(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (Ansi.strip(text):gsub("[\r\n]+", " "))
end

local MAX_CLOSED_LOOP_ROWS = 5
local LOOP_GROUP_FALLBACK_TITLE = "Fresh loop"

---@param value any
---@return integer
local function loop_nonneg_int(value)
    local n = tonumber(value)
    if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
        return 0
    end
    return math.max(0, math.floor(n))
end

--- When true, :PiSessions shows filtered-out sub-session rows (dormant, settled, etc.).
local show_hidden_children = false

---@alias pi.SessionsListStatus "busy"|"compacting"|"idle"|"exited"

---@class pi.SessionsListRow
---@field tab? pi.TabId
---@field session_id? string
---@field child_id? string Manifest child id when no live session
---@field depth? integer 0 = parent tab row, 1 = sub-session, nil = worktree group header
---@field status pi.SessionsListStatus
---@field attention integer pending attention request count
---@field ask integer pending `ask` (questionnaire) requests, a subset of `attention`:
---   the model is blocked until it is answered, so the row shows its own glyph
---   instead of the blinking busy dot
---@field done boolean last turn finished while the user was elsewhere
---@field error boolean last turn failed and the user hasn't seen it yet
---@field name? string display name (nil while still fetching)
---@field title_generating? boolean backend auto-title generation in progress
---@field subtitle? string model · thinking badge for sub-rows
---@field dormant? boolean process not running (disk only)
---@field session? pi.Session live session reference when available
---@field session_file? string Recorded transcript of a row without a live session object (a disk-only child row).
---@field is_current_view? boolean row is the tab's focused session (parent or child)
---@field is_tree_parent? boolean parent row shown while viewing a child in the tab
---@field marker_col? integer 1-based byte column of the status dot (for current-tab marker)
---@field marker_len? integer byte length of the status dot glyph
---@field has_children? boolean parent row has visible sub-sessions
---@field collapsed? boolean whether child sub-sessions are folded
---@field child_count? integer number of visible sub-sessions
---@field is_group? boolean worktree group header row (not a session)
---@field group_id? string worktree root of a group header and its members
---@field worktree? string worktree name shown on a group header / sub-session row
---@field worktree_path? string display path of a worktree group header (· the assigned
---   worktree of a sub-session row: another checkout of the *same* repository)
---@field forked_from? string display name of the session this one was forked from
---@field kind? string row kind (`"loop_group"` for a loop group row)
---@field loop_group? boolean loop group row (one per active or closed loop)
---@field loop_id? string loop id of a loop group row
---@field loop_title? string display title of a loop group row
---@field loop_state? string loop state (`"running"`, `"waiting"`, `"paused"`, `"closed"`)
---@field loop_iterations? integer round/iteration count of a loop group row
---@field loop_max_iterations? integer configured max rounds of a loop group row
---@field loop_round_status? string latest round status of a loop group row
---@field loop_round_session_id? string latest round session id (preview fallback)
---@field loop_round_session_file? string latest round transcript path (preview fallback)
---@field loop_summary? string latest round headline/excerpt shown after the round state
---@field loop_close_reason? string close reason of a closed loop group row
---@field loop_workspace? string workspace of the loop/round (viewer metadata)
---@field loop_model? any model of the loop/round (viewer metadata)
---@field loop_thinking_level? string thinking level of the loop/round (viewer metadata)
---@field loop_closed? boolean loop group row for a closed loop
---@field loop_closed_at? integer closed timestamp of a closed loop group row

---@type integer? shared list buffer
local buf = nil

---@type table<pi.TabId, integer> list window per tab
local wins = {}

---@type pi.SessionsListRow[] rows of the last render (index == buffer line)
local rows = {}

--- Per-session name cache. Weak keys drop entries together with dead
--- sessions. A string entry marks a fetch in flight.
---   name:          backend sessionName (false = fetched, none set)
---   first_message: fallback from the session file (false = none)
---@type table<pi.Session, { name: string|false, first_message: string|false, pending: boolean? }|string>
local name_cache = setmetatable({}, { __mode = "k" })

local refresh_scheduled = false

---@return pi.TabId
local function current_tab()
    return vim.api.nvim_get_current_tabpage()
end

--- Current status of a session.
---@param session pi.Session
---@return pi.SessionsListStatus
function M.status_of(session)
    if not session.rpc:is_running() then
        return "exited"
    end
    if session.chat then
        if session.chat:is_compacting() then
            return "compacting"
        end
        if session.chat:is_streaming() then
            return "busy"
        end
        return "idle"
    end
    if session._detached_compacting then
        return "compacting"
    end
    if session._detached_busy then
        return "busy"
    end
    return "idle"
end

---@param row pi.SessionsListRow
---@return boolean
local function is_child_row(row)
    return row.depth ~= nil and row.depth > 0
end

--- Status dot colors for sub-session rows (depth > 0).
--- Active (`is_current_view`) uses the current-tab blue overlay in
--- `refresh_current_markers`; this function supplies the buffer-level base.
---@param row pi.SessionsListRow
---@param tick integer
---@return string
local function child_dot_hl(row, tick)
    local active = row.is_current_view == true

    if row.status == "exited" or row.dormant then
        return "PiSessionsListIdle"
    end
    if row.error then
        if active then
            return "PiSessionsListError"
        end
        return tick % 2 == 0 and "PiSessionsListError" or "PiSessionsListDotDim"
    end
    if row.done then
        if active then
            return "PiSessionsListDone"
        end
        return tick % 2 == 0 and "PiSessionsListDone" or "PiSessionsListDotDim"
    end
    if row.status == "busy" or row.status == "compacting" then
        return tick % 2 == 0 and "PiSessionsListBusy" or "PiSessionsListDotDim"
    end
    return "PiSessionsListIdle"
end

--- Highlight group of a row's status dot at a given animation tick.
--- Busy blinks every tick, compacting at half speed; attention, idle and
--- exited are steady (their color alone carries the state).
--- Sub-session rows follow a separate active/inactive matrix; see child_dot_hl.
---@param row pi.SessionsListRow
---@param tick integer
---@return string
function M.dot_hl(row, tick)
    if is_child_row(row) then
        return child_dot_hl(row, tick)
    end
    if row.status == "exited" then
        return "PiSessionsListExited"
    end
    if row.error then
        return tick % 2 == 0 and "PiSessionsListError" or "PiSessionsListDotDim"
    end
    -- A questionnaire blocks the model outright: the row is waiting for the
    -- reader, not working, so it gets a steady marker and never the busy blink
    -- (the blink says "in progress", which is exactly what this is not).
    if (row.ask or 0) > 0 then
        return "PiSessionsListAsk"
    end
    if row.attention > 0 then
        return "PiStatusLineAttention"
    end
    if row.done then
        return tick % 2 == 0 and "PiSessionsListDone" or "PiSessionsListDotDim"
    end
    if row.status == "busy" then
        return tick % 2 == 0 and "PiSessionsListBusy" or "PiSessionsListDotDim"
    end
    if row.status == "compacting" then
        return math.floor(tick / 2) % 2 == 0 and "PiSessionsListCompacting" or "PiSessionsListDotDim"
    end
    return "PiSessionsListIdle"
end

--- Extension status key the auto-title extension uses while generating a
--- session name (extensions/title.ts). Any non-empty value = generating.
local TITLE_STATUS_KEY = "pi-title"

--- Whether the backend is currently generating a session name for a session.
---@param session pi.Session
---@return boolean
local function title_generating(session)
    local read = session.chat and session.chat.extension_status
    if type(read) ~= "function" then
        return false
    end
    local value = read(session.chat, TITLE_STATUS_KEY)
    return value ~= nil and value ~= ""
end

--- Spinner frames for the auto-title animation, rendered in place of the
--- pending placeholder while the backend generates a session name.
local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

--- Spinner frame at an animation tick (pure; drives the test hook too).
---@param tick integer
---@return string
function M.spinner_frame(tick)
    return SPINNER_FRAMES[(tick % #SPINNER_FRAMES) + 1]
end

--- Explicit fold state per parent lineage/session id.
--- true = collapsed, false = expanded. nil = use default.
---@type table<string, boolean>
local parent_folds = {}

--- Per-lineage "show hidden sub-sessions" state. true = show this parent's
--- hidden children; `show_hidden_children` is the global H switch (all
--- sessions) while this is the per-session `h` switch.
---@type table<string, boolean>
local parent_hidden = {}

--- Key for tracking fold state of a parent session.
---@param parent_sess pi.Session|string?
---@return string?
local function parent_key(parent_sess)
    if not parent_sess then
        return nil
    end
    if type(parent_sess) == "string" then
        return parent_sess
    end
    local Manifest = require("pi.subsessions.manifest")
    local lineage = Manifest.lineage_for_session(parent_sess, Manifest.workspace(parent_sess))
    if lineage and lineage ~= "" then
        return lineage
    end
    return parent_sess.id
end

--- Whether sub-sessions should start collapsed by default according to config.
---@return boolean
local function default_collapsed()
    local sl = Config.options.sessions_list
    if sl and sl.collapse_subsessions == true then
        return true
    end
    local sub_sl = Config.options.subagent and Config.options.subagent.sessions_list
    if sub_sl and (sub_sl.collapse_children == true or sub_sl.collapsed == true) then
        return true
    end
    return false
end

--- Check whether a parent session's sub-sessions are collapsed.
---@param parent_sess pi.Session|string?
---@param is_active_parent? boolean True when the current tab is actively viewing a child of this parent
---@return boolean
local function is_parent_collapsed(parent_sess, is_active_parent)
    local key = parent_key(parent_sess)
    if not key then
        return false
    end
    local explicit = parent_folds[key]
    if explicit ~= nil then
        return explicit
    end
    if is_active_parent then
        return false
    end
    return default_collapsed()
end

--- Toggle the collapsed state for a parent session.
---@param parent_sess pi.Session|string?
---@param is_active_parent? boolean
---@return boolean? new_state
local function toggle_parent_collapsed(parent_sess, is_active_parent)
    local key = parent_key(parent_sess)
    if not key then
        return nil
    end
    local current = is_parent_collapsed(parent_sess, is_active_parent)
    parent_folds[key] = not current
    return parent_folds[key]
end

--- Worktree glyph shared by the group header and the sub-session row suffix.
local WORKTREE_GLYPH = "󰙅"

--- Checkout detection and block order live in `pi.sessions.tab_order`, shared by
--- this list and every path that opens a session tab (so the rows and the tabline
--- always derive their grouping from the same detection).

--- Name and display path of an *assigned* worktree (`{ kind = "linked", path,
--- name? }`): the checkout a sub-session was handed, which is another checkout of
--- the same repository as its parent row (assignment is rejected across
--- repositories). The name is the checkout's own, else its directory name, else
--- the path itself.
---@param worktree any
---@return string? name
---@return string? path display form (`~/…`)
local function assigned_worktree_label(worktree)
    if type(worktree) ~= "table" then
        return nil, nil
    end
    local path = type(worktree.path) == "string" and worktree.path ~= "" and worktree.path or nil
    local display_path = path and vim.fn.fnamemodify(path, ":~") or nil
    local name = type(worktree.name) == "string" and worktree.name ~= "" and worktree.name or nil
    if not name and path then
        -- `:t` keeps a trailing separator, so trim it before asking for the tail.
        local trimmed = path:gsub("/+$", "")
        local base = vim.fn.fnamemodify(trimmed ~= "" and trimmed or path, ":t")
        name = base ~= "" and base or path
    end
    if not name then
        return nil, nil
    end
    return name, display_path
end

--- Fold-state key of a worktree group header. The `wt:` namespace keeps it
--- from colliding with a session lineage or session id.
---@param root string
---@return string
local function group_fold_key(root)
    return "wt:" .. root
end

--- Fold-state key of any row: a worktree group header uses its own key,
--- everything else keeps the lineage/session-id key.
---@param row pi.SessionsListRow
---@return string?
local function row_fold_key(row)
    if row.is_group then
        return row.group_id and group_fold_key(row.group_id) or nil
    end
    return parent_key(row.session) or row.session_id
end

--- Group parent rows (and their sub-session rows) by git worktree.
---
--- Groups appear only when the rows span at least two distinct worktrees, so a
--- single-worktree or non-git list keeps exactly the flat shape it has today.
--- Rows whose session cwd is not a work tree keep their order in a trailing
--- ungrouped bucket, members keep tabline order inside their group, and a
--- sub-session row inherits the worktree of the parent row above it (and names
--- it in its subtitle) — unless the child was *assigned* a worktree of its own
--- (entry.assigned_worktree, set by `append_child_row`), which is named instead.
--- A child stays nested under its parent whatever checkout it runs in: the
--- grouping and the parent's fold count follow the parent row, never the
--- child's cwd.
---
--- Group order is **first appearance in tabline order** and nothing else: a
--- group is emitted where its first tab sits, so the list keeps following the
--- tabline as tabs move and never reshuffles itself between redraws. No
--- activity clock (transcript mtime), no focus-dependent pin — both reordered
--- the headers underneath the reader and broke the row ↔ tab correspondence
--- (`:PiResume` keeps its own recency + current-checkout partition order; this
--- list is deliberately different).
---@param flat pi.SessionsListRow[]
---@return pi.SessionsListRow[]
local function group_by_worktree(flat)
    ---@type table<string, pi.SessionsListRow[]>
    local buckets = {}
    ---@type string[] group roots in first-appearance (tabline) order
    local order = {}
    ---@type table<string, pi.SessionsListWorktree>
    local infos = {}
    ---@type pi.SessionsListRow[]
    local ungrouped = {}
    ---@type string? bucket the last parent row was appended to
    local bucket = nil

    for _, row in ipairs(flat) do
        if row.depth and row.depth > 0 then
            -- Sub-session rows follow the parent row they were emitted under.
            if bucket and buckets[bucket] then
                buckets[bucket][#buckets[bucket] + 1] = row
            else
                ungrouped[#ungrouped + 1] = row
            end
        else
            local info = TabOrder.worktree_of(row.session)
            bucket = nil
            if info then
                local root = info.path
                if not buckets[root] then
                    buckets[root] = {}
                    order[#order + 1] = root
                    infos[root] = info
                end
                buckets[root][#buckets[root] + 1] = row
                bucket = root
            else
                ungrouped[#ungrouped + 1] = row
            end
        end
    end

    if #order < 2 then
        return flat
    end

    ---@type pi.SessionsListRow[]
    local out = {}
    for _, root in ipairs(order) do
        local info = infos[root]
        local members = buckets[root]
        local collapsed = parent_folds[group_fold_key(root)] == true
        -- Fixed structural size of the group: every parent row plus its
        -- sub-sessions. Taken from the parent rows' own `child_count` rather
        -- than from the emitted rows, because folding a parent removes its
        -- child rows from `members` — the group's size must not move when a
        -- row inside it folds. Only folding the group changes what is shown.
        local member_count = 0
        for _, row in ipairs(members) do
            if not (row.depth and row.depth > 0) then
                member_count = member_count + 1 + (row.child_count or 0)
            end
        end
        out[#out + 1] = {
            is_group = true,
            group_id = root,
            status = "idle",
            attention = 0,
            ask = 0,
            done = false,
            error = false,
            worktree = info.name,
            worktree_path = vim.fn.fnamemodify(root, ":~"),
            has_children = true,
            child_count = member_count,
            collapsed = collapsed,
        }
        if not collapsed then
            for _, row in ipairs(members) do
                row.group_id = root
                if row.depth and row.depth > 0 and not row.loop_group and not row.worktree then
                    row.worktree = info.name
                    row.worktree_path = vim.fn.fnamemodify(root, ":~")
                end
                out[#out + 1] = row
            end
        end
    end
    for _, row in ipairs(ungrouped) do
        out[#out + 1] = row
    end
    return out
end

--- Format a worktree group header: `󰙅 ▾ name (n) · ~/path`, the member count
--- shown while collapsed (same convention as a collapsed parent row). The fold
--- arrow follows the worktree glyph, so a leading `▾`/`▸` in the list always
--- belongs to a session's sub-session fold — the two folds stay distinguishable
--- at the same indentation instead of costing the narrow sidebar a column.
--- The count sits in front of the path: the list window does not wrap, so the
--- long path is the part cut at the right edge (with an ellipsis, see
--- `fit_row`), never the fold count. The glyph and arrow share the worktree
--- highlight, so the whole header reads as one unit.
---@param row pi.SessionsListRow
---@return string line
---@return integer[][] chunks
function M.format_group_line(row)
    local fold = row.collapsed and "▸ " or "▾ "
    local count = (row.collapsed and row.child_count and row.child_count > 0) and (" (" .. row.child_count .. ")") or ""
    local name = sanitize_text(row.worktree or WORKTREE_GLYPH)
    local path = sanitize_text(row.worktree_path or "")
    local label = name .. count
    local separator = path ~= "" and (" · " .. path) or ""
    local line = WORKTREE_GLYPH .. " " .. fold .. label .. separator
    local label_start = #WORKTREE_GLYPH + 1 + #fold
    local chunks = {
        { 0, label_start, "PiSessionsListWorktree" },
        { label_start, label_start + #label, "PiSessionsListWorktree" },
    }
    if separator ~= "" then
        local separator_start = label_start + #label
        chunks[#chunks + 1] = { separator_start, separator_start + #separator, "PiSessionsListDotDim" }
    end
    return line, chunks
end

--- Status glyph of a row. `◌` marks a session whose process is gone, `󰆆` a
--- session blocked on the `ask` tool (the same icon the ask block carries in
--- the chat history), and `●` every other state — the highlight colours are what
--- tell busy / compacting / attention / done / error apart.
local GLYPH_IDLE = "●"
local GLYPH_DORMANT = "◌"
local GLYPH_ASK = "󰆆"

--- @param row pi.SessionsListRow
--- @return string
function M.status_glyph(row)
    if row.dormant then
        return GLYPH_DORMANT
    end
    if (row.ask or 0) > 0 then
        return GLYPH_ASK
    end
    return GLYPH_IDLE
end

--- Columns a row keeps clear at the right edge, so the ellipsis never sits in
--- the last cell next to the split separator.
local ROW_RIGHT_PAD = 1

--- Display columns and byte length of the UTF-8 character starting at `i`.
---@param s string
---@param i integer
---@return integer cells
---@return integer len
local function char_cells(s, i)
    local byte = s:byte(i)
    if byte < 0x80 then
        return 1, 1
    end
    local len = byte >= 0xF0 and 4 or (byte >= 0xE0 and 3 or 2)
    return vim.fn.strdisplaywidth(s:sub(i, i + len - 1)), len
end

--- Cut `line` to at most `width` display columns, ending with `…` when it does
--- not fit. Chunk byte ranges are clamped (and dropped once they start past the
--- cut) so no highlight points outside the returned line; the first chunk is the
--- row's leading glyph (status dot / fold prefix) and stays (clamped) so the
--- current-tab marker keeps its anchor.
---@param line string
---@param chunks integer[][]
---@param width integer
---@return string line
---@return integer[][] chunks
local function fit_row(line, chunks, width)
    if width <= 0 or vim.fn.strdisplaywidth(line) <= width then
        return line, chunks
    end
    local budget = width - 1 -- the ellipsis itself takes one column
    local cells = 0
    local i = 1
    while i <= #line do
        local char_width, len = char_cells(line, i)
        if cells + char_width > budget then
            break
        end
        cells = cells + char_width
        i = i + len
    end
    local out = line:sub(1, i - 1) .. "…"
    local clamped = { { chunks[1][1], math.min(chunks[1][2], #out), chunks[1][3] } }
    for n = 2, #chunks do
        local chunk = chunks[n]
        if chunk[1] < #out then
            clamped[#clamped + 1] = { chunk[1], math.max(chunk[1], math.min(chunk[2], #out)), chunk[3] }
        end
    end
    return out, clamped
end

--- Glyph, status word and fixed highlight of one loop group row, driven by the
--- projected phase and round outcome. Closed loops never show `running`; a
--- history-only loop is closed even if its last ledger record was left running
--- (the projection reports it as `interrupted`).
---@param row pi.SessionsListRow
---@return string glyph
---@return string status_text
---@return string hl
local function loop_group_visual(row)
    local closed = row.loop_closed == true
    local state = type(row.loop_state) == "string" and row.loop_state or (closed and "closed" or "waiting")
    local round_status = type(row.loop_round_status) == "string" and row.loop_round_status or nil
    if closed or state == "closed" then
        if round_status == "failed" or row.loop_close_reason == "failed" then
            return "✗", "failed", "PiLoopRoundFailed"
        end
        return "✓", "finished", "PiLoopRoundSuccess"
    end
    if state == "paused" then
        return "⏸", "paused", "PiLoopCardWarn"
    end
    if state == "running" then
        if round_status == "failed" then
            return "✗", "failed", "PiLoopRoundFailed"
        end
        if round_status == "aborted" then
            return "⏹", "aborted", "PiLoopRoundAborted"
        end
        if round_status == "interrupted" then
            return "⚠", "interrupted", "PiLoopRoundInterrupted"
        end
        if round_status == "completed" or round_status == "finished" then
            return "⏵", "finished", "PiLoopRoundSuccess"
        end
        return "↻", "running", "PiLoopRoundRunning"
    end
    if state == "waiting" then
        return "◷", "waiting", "PiLoopCardMeta"
    end
    return "·", sanitize_text(state), "PiLoopCardMuted"
end

--- Format a loop group row: `  └─ <glyph> <title> · R<n>[/<m>] <status>` plus
--- the legacy `N 轮` suffix when no max is known and the latest round headline
--- when the projection has one. One row per loop; the title is the fixed task
--- title (never prompt/UUID/log), chunks use only the fixed PiLoopCard* /
--- PiLoopRound* highlight groups, and `width` cuts to 42 columns readably.
---@param row pi.SessionsListRow
---@param _tick integer
---@return string line
---@return integer[][] chunks
local function format_loop_group_line(row, _tick)
    local prefix = "  └─ "
    local glyph, status_text, status_hl = loop_group_visual(row)
    local title = sanitize_text(row.loop_title or LOOP_GROUP_FALLBACK_TITLE)
    if title == "" or (row.loop_id and title == row.loop_id) then
        title = LOOP_GROUP_FALLBACK_TITLE
    end
    local iterations = loop_nonneg_int(row.loop_iterations)
    local max_iterations = tonumber(row.loop_max_iterations)
    local round_text = "R" .. tostring(iterations)
    if max_iterations and max_iterations > 0 then
        round_text = round_text .. "/" .. tostring(math.floor(max_iterations))
    end
    local round_suffix = ""
    if not (max_iterations and max_iterations > 0) and iterations > 0 then
        round_suffix = " · " .. tostring(iterations) .. " 轮"
    end
    local summary = row.loop_summary and sanitize_text(row.loop_summary) or ""
    local meta_text = " · " .. round_text .. " " .. status_text .. round_suffix
    local line = prefix .. glyph .. " " .. title .. meta_text
    local meta_end = #line
    if summary ~= "" then
        line = line .. " · " .. summary
    end
    local glyph_start = #prefix
    local title_start = glyph_start + #glyph + 1
    local title_end = title_start + #title
    local summary_hl = status_text == "failed" and "PiLoopCardError"
        or (status_text == "paused" or status_text == "aborted" or status_text == "interrupted") and "PiLoopCardWarn"
        or "PiLoopCardResult"
    local chunks = {
        { glyph_start, glyph_start + #glyph, status_hl },
        { title_start, title_end, "PiLoopCardTitle" },
        { title_end, meta_end, "PiLoopCardMeta" },
    }
    if summary ~= "" then
        chunks[#chunks + 1] = { meta_end, #line, summary_hl }
    end
    return line, chunks
end

--- Format a row: the status dot at the left edge, the name right after it.
--- While the backend generates a title the pending placeholder is animated.
--- Chunks are byte ranges: { col_start, col_end, hl_group }.
--- `width` is the panel's real text width in columns; when given, a row that
--- does not fit is cut with an ellipsis instead of overrunning the window (where
--- Neovim would clip it silently and the tail would be lost).
---@param row pi.SessionsListRow
---@param tick integer
---@param width? integer
---@return string line
---@return integer[][] chunks
function M.format_line(row, tick, width)
    if row.is_group then
        local line, chunks = M.format_group_line(row)
        if width then
            return fit_row(line, chunks, width)
        end
        return line, chunks
    end
    if row.loop_group then
        local line, chunks = format_loop_group_line(row, tick)
        if width then
            return fit_row(line, chunks, width)
        end
        return line, chunks
    end
    local dot = M.status_glyph(row)
    local pending = row.name == nil
    local name = sanitize_text(row.name or "…")
    local extra = {}
    if row.subtitle and row.subtitle ~= "" then
        extra[#extra + 1] = sanitize_text(row.subtitle)
    end
    if row.worktree then
        extra[#extra + 1] = WORKTREE_GLYPH .. " " .. sanitize_text(row.worktree)
    end
    local subtitle = #extra > 0 and (" · " .. table.concat(extra, " · ")) or ""
    local forked = row.forked_from and (" ↳ forked from " .. sanitize_text(row.forked_from)) or ""
    local provisional = pending or name == "(unnamed)"
    local spinner = row.title_generating and provisional and M.spinner_frame(tick)

    local prefix
    local count = ""
    local has_fold = false
    if row.depth and row.depth > 0 then
        prefix = "  └─ "
    elseif row.has_children then
        prefix = row.collapsed and "▸ " or "▾ "
        count = (row.collapsed and row.child_count and row.child_count > 0) and (" (" .. row.child_count .. ")") or ""
        has_fold = true
    else
        prefix = "  "
    end

    local line = prefix .. dot .. " " .. (spinner and spinner .. " " or "") .. name .. forked .. subtitle .. count
    local dot_start = #prefix
    local name_start = dot_start + #dot + 1 + (spinner and #spinner + 1 or 0)
    local chunks = {
        { dot_start, dot_start + #dot, M.dot_hl(row, tick) },
        { name_start, name_start + #name + #forked + #subtitle, pending and "PiSessionsListPending" or "Normal" },
    }
    if #forked > 0 then
        chunks[#chunks + 1] = { name_start + #name, name_start + #name + #forked, "PiSessionsListDotDim" }
    end
    if spinner then
        table.insert(chunks, 2, { name_start - #spinner - 1, name_start - 1, "PiSessionsListSpinner" })
    end
    if has_fold then
        table.insert(chunks, { 0, #prefix, "PiSessionsListDotDim" })
        if #count > 0 then
            table.insert(chunks, { #line - #count, #line, "PiSessionsListDotDim" })
        end
    end
    if width then
        line, chunks = fit_row(line, chunks, width)
    end
    return line, chunks
end

--- Child rows whose completion green blink was acknowledged by the user.
---@type table<string, true>
local child_completion_seen = {}

--- Acknowledge a sub-session's completion notification (stops the green blink).
---@param child_id string
function M.mark_child_completion_seen(child_id)
    if type(child_id) ~= "string" or child_id == "" then
        return
    end
    if not child_completion_seen[child_id] then
        child_completion_seen[child_id] = true
        M.request_refresh()
    end
end

--- Acknowledge completed sub-sessions whose report was already injected into the parent.
--- Called on TabEnter while viewing the parent (mirrors parent `clear_flags` for children).
---@param parent pi.Session
function M.acknowledge_reported_children(parent)
    if not parent then
        return
    end
    local Manifest = require("pi.subsessions.manifest")
    local cwd = Manifest.workspace(parent)
    local lineage = Manifest.lineage_for_session(parent, cwd)
    if lineage == "" then
        return
    end
    local changed = false
    for _, entry in ipairs(Manifest.children_of(lineage, cwd)) do
        local child_id = entry._id
        if entry.status == "completed" and entry.reported and type(child_id) == "string" and child_id ~= "" then
            if not child_completion_seen[child_id] then
                child_completion_seen[child_id] = true
                changed = true
            end
        end
    end
    if changed then
        M.request_refresh()
    end
end

--- Acknowledge reported children when `parent` is the focused session on the current tab.
---@param parent pi.Session?
function M.acknowledge_reported_children_for_current_tab(parent)
    if not parent or parent.view_parent_id then
        return
    end
    local tab = parent.attached_tab
    if not tab or tab ~= vim.api.nvim_get_current_tabpage() then
        return
    end
    M.acknowledge_reported_children(parent)
end

---@param out pi.SessionsListRow[]
---@param entry pi.SubsessionManifestEntry
---@param tab? pi.TabId
---@param opts { is_current_view?: boolean }
local function append_child_row(out, entry, tab, opts)
    local Sessions = require("pi.sessions.manager")
    local child_id = entry._id
    local child = child_id and Sessions.get_by_id(child_id)
    local cfg = entry.config or {}
    local model = cfg.model
    local subtitle = model and (model.id .. (cfg.thinking_level and (" · " .. cfg.thinking_level) or "")) or ""
    local dormant = entry.status == "dormant" or (child and not child.rpc:is_running())
    -- A child may be assigned its own checkout (sub-agent worktree isolation):
    -- name that one, never the parent's group worktree it would otherwise
    -- inherit.
    local assigned_name, assigned_path = assigned_worktree_label(entry.assigned_worktree)
    out[#out + 1] = {
        tab = tab,
        child_id = child_id,
        session_id = child_id,
        depth = 1,
        status = dormant and "exited" or (child and M.status_of(child) or "idle"),
        attention = 0,
        -- The `ask` tool is injected into parent sessions only, so a child row
        -- can never be blocked on a questionnaire.
        ask = 0,
        -- Sub-session rows never use the parent-style green "done" blink; completion is
        -- surfaced in the parent chat instead. `child_completion_seen` only controls list visibility.
        done = false,
        error = entry.status == "failed",
        name = entry.name,
        title_generating = false,
        subtitle = subtitle,
        dormant = dormant,
        session = child,
        session_file = type(entry.session_file) == "string" and entry.session_file ~= "" and entry.session_file or nil,
        is_current_view = opts.is_current_view == true,
        worktree = assigned_name,
        worktree_path = assigned_path,
    }
end

---@return pi.SessionsListChildFilterCtx
local function child_filter_ctx()
    local Sessions = require("pi.sessions.manager")
    return {
        completion_seen = function(id)
            return child_completion_seen[id] == true
        end,
        process_alive = function(id)
            local child = Sessions.get_by_id(id)
            return child ~= nil and child.rpc:is_running()
        end,
        process_running = function(id)
            local child = Sessions.get_by_id(id)
            if not child or not child.rpc:is_running() then
                return false
            end
            local st = M.status_of(child)
            return st == "busy" or st == "compacting"
        end,
    }
end

--- One parent row's plan: the live session that produced the row and the
--- session its children are attributed to (`view_parent_id` when the tab is
--- viewing a child).
---@class pi.SessionsListRowPlan
---@field session pi.Session
---@field root pi.Session
---@field in_child_view boolean

--- Live sessions sharing one manifest lineage, deduplicated by root id in
--- tabline order.
---@class pi.SessionsListLineageGroup
---@field roots { id: string, session: pi.Session, index: integer }[]
---@field viewers table<string, string> child session id -> root id of the row viewing it
---@field seen table<string, true> root ids already collected

--- Pick the owning root for one child entry: the row viewing the child, then
--- the root whose conversation epoch spawned it (preferring the conversation the
--- lineage is named after on ties), then the root the lineage is named after,
--- then the first tabline row.
---@param group pi.SessionsListLineageGroup
---@param entry pi.SubsessionManifestEntry
---@return string? owner_root_id
local function resolve_owner_for_entry(group, entry)
    local child_id = entry._id
    if type(child_id) == "string" then
        local viewer = group.viewers[child_id]
        if viewer then
            return viewer
        end
    end
    local epoch = entry.parent_epoch or 0
    ---@type { id: string, session: pi.Session, index: integer }?
    local best = nil
    for _, root in ipairs(group.roots) do
        if (root.session.conversation_epoch or 0) == epoch then
            if not best or (root.id == entry.parent_id and best.id ~= entry.parent_id) then
                best = root
            end
        end
    end
    if best then
        return best.id
    end
    for _, root in ipairs(group.roots) do
        if root.id == entry.parent_id then
            return root.id
        end
    end
    return group.roots[1] and group.roots[1].id or nil
end

--- Resolve which live session owns each manifest child when several live
--- sessions share one lineage (a `/new` conversation and the original session
--- resumed in another tab): a lineage is not unique across live sessions, so
--- attributing children by lineage alone renders the same child under two rows.
---
--- A lineage with a single live root gets no restriction, so a running child
--- spawned before `/new` stays visible in the same tab and a resumed
--- conversation keeps its own children.
---@param rows pi.SessionsListRowPlan[]
---@return table<string, table<string, string>>? lineage -> (child id -> owning session id)
local function resolve_child_owners(rows)
    local Manifest = require("pi.subsessions.manifest")
    ---@type table<string, pi.SessionsListLineageGroup>
    local groups = {}
    for index, row in ipairs(rows) do
        local lineage = Manifest.lineage_for_session(row.root, Manifest.workspace(row.root))
        if lineage ~= "" then
            local group = groups[lineage]
            if not group then
                group = { roots = {}, viewers = {}, seen = {} }
                groups[lineage] = group
            end
            local root_id = row.root.id
            if type(root_id) == "string" and not group.seen[root_id] then
                group.seen[root_id] = true
                group.roots[#group.roots + 1] = { id = root_id, session = row.root, index = index }
            end
            if row.in_child_view and type(row.session.id) == "string" then
                -- The child-view row owns the child its tab shows.
                group.viewers[row.session.id] = root_id
            end
        end
    end

    ---@type table<string, table<string, string>>?
    local owners = nil
    for lineage, group in pairs(groups) do
        if #group.roots > 1 then
            owners = owners or {}
            ---@type table<string, string>
            local by_child = {}
            -- Roots of one lineage share the workspace that owns its children.
            local group_cwd = Manifest.workspace(group.roots[1].session)
            for _, entry in ipairs(Manifest.children_of(lineage, group_cwd)) do
                local child_id = entry._id
                if type(child_id) == "string" and child_id ~= "" then
                    by_child[child_id] = resolve_owner_for_entry(group, entry)
                end
            end
            owners[lineage] = by_child
        end
    end
    return owners
end

---@param rounds any
---@return integer
local function loop_rounds_count(rounds)
    if type(rounds) ~= "table" then
        return 0
    end
    local max = 0
    for _, round in ipairs(rounds) do
        local iteration = type(round) == "table" and loop_nonneg_int(round.iteration) or 0
        if iteration > max then
            max = iteration
        end
    end
    if max > 0 then
        return max
    end
    return loop_nonneg_int(#rounds)
end

---@param candidate any
---@param loop_id string
---@return string
local function loop_group_title(candidate, loop_id)
    local title = type(candidate) == "string" and vim.trim(candidate) or ""
    if title == "" or (type(loop_id) == "string" and title == loop_id) then
        return LOOP_GROUP_FALLBACK_TITLE
    end
    return title
end

--- Read active loop snapshots and the persisted history lazily and without
--- throwing when the loop module is missing or unavailable.
---@param session pi.Session
---@return table[] active
---@return table? history
local function read_loop_state(session)
    local ok, Loop = pcall(require, "pi.loop")
    if not ok or type(Loop) ~= "table" then
        return {}, nil
    end
    local active = {}
    if type(Loop.list) == "function" then
        local ok_list, list = pcall(Loop.list, session)
        if ok_list and type(list) == "table" then
            active = list
        end
    end
    local history = nil
    if type(Loop.history) == "function" then
        local ok_history, snapshot = pcall(Loop.history, session)
        if ok_history and type(snapshot) == "table" then
            history = snapshot
        end
    end
    return active, history
end

---@param out pi.SessionsListRow[]
---@param session pi.Session
---@param tab? pi.TabId
---@param spec { loop_id: string, title: any, state?: string, iterations?: any, max_iterations?: any, round_status?: string, round_session_id?: string, round_session_file?: string, summary?: string, close_reason?: string, workspace?: string, model?: any, thinking_level?: string, closed?: boolean, closed_at?: any }
local function append_loop_group_row(out, session, tab, spec)
    local closed = spec.closed == true
    local state = type(spec.state) == "string" and spec.state ~= "" and spec.state or (closed and "closed" or "waiting")
    local iterations = loop_nonneg_int(spec.iterations)
    local max_iterations = tonumber(spec.max_iterations)
    local round_status = type(spec.round_status) == "string" and spec.round_status ~= "" and spec.round_status or nil
    local title = loop_group_title(spec.title, spec.loop_id)
    local status
    if closed then
        status = "exited"
    elseif state == "running" or round_status == "running" then
        status = "busy"
    else
        status = "idle"
    end
    local round_session_id = type(spec.round_session_id) == "string"
            and spec.round_session_id ~= ""
            and spec.round_session_id
        or nil
    local round_session_file = type(spec.round_session_file) == "string"
            and spec.round_session_file ~= ""
            and spec.round_session_file
        or nil
    local summary = type(spec.summary) == "string"
            and vim.trim(spec.summary:gsub("[\r\n]+", " ")) ~= ""
            and vim.trim(spec.summary:gsub("[\r\n]+", " "))
        or nil
    out[#out + 1] = {
        kind = "loop_group",
        loop_group = true,
        tab = tab,
        depth = 1,
        status = status,
        attention = 0,
        ask = 0,
        done = false,
        error = closed and spec.close_reason == "failed" or false,
        name = title,
        title_generating = false,
        session = session,
        is_current_view = false,
        dormant = closed,
        loop_id = spec.loop_id,
        loop_title = title,
        loop_state = state,
        loop_iterations = iterations,
        loop_max_iterations = max_iterations and max_iterations > 0 and math.floor(max_iterations) or nil,
        loop_round_status = round_status,
        loop_round_session_id = round_session_id,
        loop_round_session_file = round_session_file,
        loop_summary = summary,
        loop_close_reason = type(spec.close_reason) == "string" and spec.close_reason ~= "" and spec.close_reason
            or nil,
        loop_workspace = type(spec.workspace) == "string" and spec.workspace ~= "" and spec.workspace or nil,
        loop_model = spec.model,
        loop_thinking_level = type(spec.thinking_level) == "string"
                and spec.thinking_level ~= ""
                and spec.thinking_level
            or nil,
        loop_closed = closed,
        loop_closed_at = closed and tonumber(spec.closed_at) or nil,
    }
end

--- Fallback projection when pi.loop_view is unavailable: keep the old
--- active-list/history ordering and shape without touching loop internals.
---@param active table[]
---@param history any
---@return table[]
local function fallback_loop_views(active, history)
    ---@type table<string, boolean>
    local seen = {}
    ---@type table[]
    local active_list = {}
    for _, snapshot in ipairs(active) do
        if type(snapshot) == "table" and type(snapshot.id) == "string" and snapshot.id ~= "" then
            if not seen[snapshot.id] then
                seen[snapshot.id] = true
                active_list[#active_list + 1] = snapshot
            end
        end
    end
    table.sort(active_list, function(a, b)
        local ac = tonumber(a.created_at) or 0
        local bc = tonumber(b.created_at) or 0
        if ac ~= bc then
            return ac < bc
        end
        return tostring(a.id) < tostring(b.id)
    end)
    local out = {}
    for _, snapshot in ipairs(active_list) do
        local state = type(snapshot.state) == "string" and snapshot.state or "waiting"
        out[#out + 1] = {
            loop_id = snapshot.id,
            title = snapshot.title,
            phase = state == "running" and "running" or (state == "paused" and "paused" or "waiting"),
            live = true,
            closed = false,
            iteration = tonumber(snapshot.iterations) or 0,
            max_iterations = tonumber(snapshot.max_iterations),
            workspace = snapshot.workspace,
            model = snapshot.model,
            thinking_level = snapshot.thinking_level,
            rounds = {},
        }
    end
    local history_rounds = type(history) == "table" and type(history.rounds) == "table" and history.rounds or {}
    local closed_list = {}
    if type(history) == "table" and type(history.loops) == "table" then
        for key, meta in pairs(history.loops) do
            if type(meta) == "table" then
                local loop_id = type(meta.id) == "string" and meta.id ~= "" and meta.id
                    or (type(key) == "string" and key or nil)
                if type(loop_id) == "string" and loop_id ~= "" and not seen[loop_id] then
                    seen[loop_id] = true
                    local rounds_list = history_rounds[loop_id]
                    local latest = type(rounds_list) == "table" and rounds_list[1] or nil
                    local iterations = tonumber(meta.iterations)
                        or (type(latest) == "table" and tonumber(latest.iteration))
                        or loop_rounds_count(rounds_list)
                    closed_list[#closed_list + 1] = {
                        loop_id = loop_id,
                        title = meta.title,
                        phase = "closed",
                        live = false,
                        closed = true,
                        iteration = iterations or 0,
                        max_iterations = tonumber(meta.max_iterations),
                        close_reason = meta.close_reason,
                        closed_at = tonumber(meta.closed_at) or 0,
                        workspace = meta.workspace,
                        model = meta.model,
                        thinking_level = meta.thinking_level,
                        rounds = type(rounds_list) == "table" and rounds_list or {},
                    }
                end
            end
        end
    end
    table.sort(closed_list, function(a, b)
        if a.closed_at ~= b.closed_at then
            return a.closed_at > b.closed_at
        end
        return tostring(a.loop_id) < tostring(b.loop_id)
    end)
    for _, view in ipairs(closed_list) do
        out[#out + 1] = view
    end
    return out
end

--- Build loop group rows for one parent session from the read-only loop
--- projection (`pi.loop_view.views`): active loops first, then the most recent
--- closed loops from history (capped). One row per loop; history-only rounds
--- never report `running` (the projection marks a stale running round as
--- `interrupted`), and manifest `loop_round` children are never flattened.
---@param session pi.Session
---@param tab? pi.TabId
---@return pi.SessionsListRow[]
local function build_loop_group_rows(session, tab)
    if type(session) ~= "table" then
        return {}
    end
    local active, history = read_loop_state(session)
    ---@type table<string, table>
    local snapshots = {}
    for _, snapshot in ipairs(active) do
        if type(snapshot) == "table" and type(snapshot.id) == "string" and snapshot.id ~= "" then
            if not snapshots[snapshot.id] then
                snapshots[snapshot.id] = snapshot
            end
        end
    end
    local views
    local ok_view, View = pcall(require, "pi.loop_view")
    if ok_view and type(View) == "table" and type(View.views) == "function" then
        local ok_views, projected = pcall(View.views, active, history)
        if ok_views and type(projected) == "table" then
            views = projected
        end
    end
    if type(views) ~= "table" then
        views = fallback_loop_views(active, history)
    end
    ---@type pi.SessionsListRow[]
    local result = {}
    local closed_count = 0
    for _, view in ipairs(views) do
        if type(view) == "table" and type(view.loop_id) == "string" and view.loop_id ~= "" then
            local loop_id = view.loop_id
            local snapshot = snapshots[loop_id]
            local live = view.live == true
            local phase = type(view.phase) == "string" and view.phase or "unknown"
            local closed = (not live) or phase == "closed" or phase == "unknown"
            if not closed or closed_count < MAX_CLOSED_LOOP_ROWS then
                if closed then
                    closed_count = closed_count + 1
                end
                local latest = view.current_round or view.latest_round
                local iterations = loop_nonneg_int(view.iteration)
                if iterations <= 0 and type(latest) == "table" then
                    iterations = loop_nonneg_int(latest.iteration)
                end
                if iterations <= 0 and type(view.rounds) == "table" then
                    iterations = loop_rounds_count(view.rounds)
                end
                if iterations <= 0 and snapshot then
                    iterations = loop_nonneg_int(snapshot.iterations)
                end
                local round_status = type(latest) == "table" and type(latest.status) == "string" and latest.status
                    or (type(snapshot) == "table" and type(snapshot.round_status) == "string" and snapshot.round_status)
                    or nil
                local round_session_id = type(latest) == "table"
                        and (type(latest.session_id) == "string" and latest.session_id ~= "" and latest.session_id or (type(
                            latest.round_session_id
                        ) == "string" and latest.round_session_id ~= "" and latest.round_session_id))
                    or (type(snapshot) == "table" and type(snapshot.round_session_id) == "string" and snapshot.round_session_id ~= "" and snapshot.round_session_id)
                    or nil
                local round_session_file = type(latest) == "table"
                        and (type(latest.session_file) == "string" and latest.session_file ~= "" and latest.session_file or (type(
                            latest.round_session_file
                        ) == "string" and latest.round_session_file ~= "" and latest.round_session_file))
                    or (type(snapshot) == "table" and type(snapshot.round_session_file) == "string" and snapshot.round_session_file ~= "" and snapshot.round_session_file)
                    or nil
                local summary = type(latest) == "table"
                        and (type(latest.headline) == "string" and latest.headline ~= "" and latest.headline or (type(
                            latest.excerpt
                        ) == "string" and latest.excerpt ~= "" and latest.excerpt or nil))
                    or nil
                local title = type(view.title) == "string" and view.title ~= "" and view.title
                    or (type(snapshot) == "table" and snapshot.title)
                    or nil
                append_loop_group_row(result, session, tab, {
                    loop_id = loop_id,
                    title = title,
                    state = closed and "closed" or phase,
                    iterations = iterations,
                    max_iterations = view.max_iterations or (snapshot and snapshot.max_iterations),
                    round_status = round_status,
                    round_session_id = round_session_id,
                    round_session_file = round_session_file,
                    summary = summary,
                    close_reason = view.close_reason,
                    workspace = view.workspace or (snapshot and snapshot.workspace),
                    model = view.model or (snapshot and snapshot.model),
                    thinking_level = view.thinking_level or (snapshot and snapshot.thinking_level),
                    closed = closed,
                    closed_at = view.closed_at or (closed and type(snapshot) == "table" and snapshot.closed_at or nil),
                })
            end
        end
    end
    return result
end

--- Get visible child entries for a parent session.
---@param parent_sess pi.Session?
---@param current_child_id? string
---@param owned? table<string, string> child id -> owning session id (multi-root lineages only)
---@return { entry: pi.SubsessionManifestEntry, is_current: boolean }[]
local function get_visible_children(parent_sess, current_child_id, owned)
    if not parent_sess then
        return {}
    end
    local Manifest = require("pi.subsessions.manifest")
    -- Child rows live in the parent session's workspace manifest.
    local cwd = Manifest.workspace(parent_sess)
    local lineage = Manifest.lineage_for_session(parent_sess, cwd)
    if lineage == "" then
        return {}
    end
    local epoch = parent_sess.conversation_epoch or 0
    local ctx = child_filter_ctx()
    local visible_entries = {}
    local hidden_shown = show_hidden_children or (parent_hidden[parent_key(parent_sess) or lineage] == true)
    local is_loop_round_entry = type(Manifest.is_loop_round) == "function" and Manifest.is_loop_round
        or function(entry)
            return type(entry) == "table" and entry.kind == "loop_round"
        end
    for _, entry in ipairs(Manifest.children_of(lineage, cwd)) do
        -- Loop rounds are represented by one loop group row per loop instead
        -- of one flat child row per manifest round.
        if not is_loop_round_entry(entry) then
            local child_id = entry._id
            local owner = type(child_id) == "string" and owned and owned[child_id] or nil
            -- A child owned by another live session on the same lineage is rendered
            -- by that session's row only, never here.
            if owner == nil or owner == parent_sess.id then
                local is_current = type(current_child_id) == "string" and child_id == current_child_id
                local same_epoch = (entry.parent_epoch or 0) == epoch
                local alive = type(child_id) == "string"
                    and entry.status == "active"
                    and ctx.process_alive
                    and ctx.process_alive(child_id)
                local visible = is_current
                    or hidden_shown
                    or alive
                    or (same_epoch and ChildFilter.child_visible(entry, ctx))
                if visible then
                    visible_entries[#visible_entries + 1] = {
                        entry = entry,
                        is_current = is_current,
                    }
                end
            end
        end
    end
    return visible_entries
end

--- Toggle whether hidden sub-session rows are shown in :PiSessions.
--- Without a parent session this is the global `H` switch (every session);
--- with one, only that lineage's hidden rows toggle (the `h` key).
---@param parent_sess? pi.Session|string
---@return boolean new_state
function M.toggle_show_hidden_children(parent_sess)
    if parent_sess == nil then
        show_hidden_children = not show_hidden_children
        M.request_refresh()
        return show_hidden_children
    end
    local key = parent_key(parent_sess)
    if not key then
        return false
    end
    parent_hidden[key] = not (parent_hidden[key] == true)
    M.request_refresh()
    return parent_hidden[key]
end

---@return boolean
function M.show_hidden_children()
    return show_hidden_children
end

--- Display name of the session this one was forked from, for the
--- `↳ forked from …` marker. `session.forked_from` is set client-side by
--- :PiFork (pi records no lineage in the session file, and the fork RPC
--- response carries only the message text), so accept a plain string or a
--- table with a name/label/session-file.
---@param session pi.Session?
---@return string?
local function forked_from_label(session)
    local from = session and session.forked_from
    if type(from) == "string" then
        return from ~= "" and from or nil
    end
    if type(from) ~= "table" then
        return nil
    end
    for _, key in ipairs({ "name", "label", "session_name" }) do
        local value = from[key]
        if type(value) == "string" and value ~= "" then
            return value
        end
    end
    -- Worktree forks record the source transcript file; its basename is the
    -- best available label when no name was captured.
    local file = from.session_file
    if type(file) == "string" and file ~= "" then
        return vim.fn.fnamemodify(file, ":t:r")
    end
    return nil
end

--- Normalize a pending-request reading for one session.
--- `build_rows` takes a `pending_of` function; a plain number still means "the
--- attention count only" (a caller that knows nothing about kinds, as older
--- call sites and specs do), a table may carry `ask` for the marker.
---@param value integer|{ count: integer, ask: integer }|nil
---@return integer count
---@return integer ask
local function normalize_pending(value)
    if type(value) == "table" then
        return math.max(tonumber(value.count) or 0, 0), math.max(tonumber(value.ask) or 0, 0)
    end
    return math.max(tonumber(value) or 0, 0), 0
end

--- Build a parent (depth 0) row for a live session process.
---@param out pi.SessionsListRow[]
---@param session pi.Session
---@param tab? pi.TabId
---@param opts { is_current_view?: boolean, is_tree_parent?: boolean, name?: string?, has_children?: boolean, collapsed?: boolean, child_count?: integer }
local function append_parent_row(out, session, tab, opts, pending_of, name_of, flags_of, generating_of)
    local sid = session.id
    local f = flags_of and flags_of(session) or nil
    local attention, ask = normalize_pending(pending_of and pending_of(session) or nil)
    out[#out + 1] = {
        tab = tab,
        session_id = sid,
        depth = 0,
        status = M.status_of(session),
        attention = attention,
        ask = ask,
        done = f ~= nil and f.done == true,
        error = f ~= nil and f.error == true,
        name = opts.name or name_of(session),
        title_generating = generating_of ~= nil and generating_of(session) == true,
        session = session,
        is_current_view = opts.is_current_view == true,
        is_tree_parent = opts.is_tree_parent == true,
        has_children = opts.has_children == true,
        collapsed = opts.collapsed == true,
        child_count = opts.child_count,
        forked_from = forked_from_label(session),
    }
end

--- Fallback display name for a detached parent process (no tab chat).
---@param session pi.Session
---@return string?
local function name_from_session_file(session)
    if type(session.session_file) ~= "string" or session.session_file == "" then
        return nil
    end
    local info = require("pi.sessions.history").parse(session.session_file)
    if not info then
        return nil
    end
    if info.name and info.name ~= "" then
        return info.name
    end
    if info.first_message and info.first_message ~= "" then
        return info.first_message
    end
    return nil
end

--- Build display rows from live sessions.
---@param sessions pi.Session[]
---@param pending_of fun(session: pi.Session): integer|{ count: integer, ask: integer }
---   The session's own pending attention requests: a plain number (the count)
---   or `{ count, ask }` when the caller also knows how many of them are `ask`
---   questionnaires. Read per SESSION, not per tab: a detached parent keeps its
---   count, and a row never shows a request that belongs to another session.
---@param name_of fun(session: pi.Session): string?
---@param flags_of? fun(session: pi.Session): { done: boolean, error: boolean }
---@param generating_of? fun(session: pi.Session): boolean
---@return pi.SessionsListRow[]
function M.build_rows(sessions, pending_of, name_of, flags_of, generating_of)
    local Sessions = require("pi.sessions.manager")
    local Manifest = require("pi.subsessions.manifest")

    -- Row plan first: ownership needs every root before any row renders.
    ---@type pi.SessionsListRowPlan[]
    local plans = {}
    for _, session in ipairs(sessions) do
        local in_child_view = session.view_parent_id ~= nil
        ---@type pi.Session?
        local root = session
        if in_child_view then
            root = Sessions.get_by_id(session.view_parent_id)
        end
        if root then
            plans[#plans + 1] = { session = session, root = root, in_child_view = in_child_view }
        end
    end

    local owners = resolve_child_owners(plans)

    --- Child id -> root key of the parent session that claimed it in this call.
    --- Rows of the SAME parent session (a parent's own tab row plus a tab
    --- viewing one of its children) keep rendering the same children, so the
    --- viewer row keeps its current-view marker; rows of a DIFFERENT parent
    --- session never render a child another parent claimed.
    ---@type table<string, string>
    local claimed = {}

    ---@type pi.SessionsListRow[]
    local out = {}
    for index, plan in ipairs(plans) do
        local session = plan.session
        local root = plan.root
        local tab = session.tab
        -- Stable key per parent session; a session without an id stays independent.
        local root_key = type(root.id) == "string" and root.id or ("row:" .. tostring(index))
        local owned = owners and owners[Manifest.lineage_for_session(root, Manifest.workspace(root))] or nil
        local visible_children = get_visible_children(root, plan.in_child_view and session.id or nil, owned)
        ---@type { entry: pi.SubsessionManifestEntry, is_current: boolean }[]
        local pending = {}
        for _, item in ipairs(visible_children) do
            local child_id = item.entry._id
            local claimer = type(child_id) == "string" and claimed[child_id] or nil
            if claimer == nil or claimer == root_key then
                if type(child_id) == "string" then
                    claimed[child_id] = root_key
                end
                pending[#pending + 1] = item
            end
        end

        local loop_rows = build_loop_group_rows(root, tab)
        local child_count = #pending + #loop_rows
        local has_children = child_count > 0
        local collapsed
        if plan.in_child_view then
            local is_active_parent = tab == nil or tab == current_tab()
            collapsed = has_children and is_parent_collapsed(root, is_active_parent) or false
            append_parent_row(out, root, tab, {
                is_current_view = false,
                is_tree_parent = true,
                name = name_of(root) or name_from_session_file(root),
                has_children = has_children,
                collapsed = collapsed,
                child_count = child_count,
            }, pending_of, name_of, flags_of, generating_of)
        else
            collapsed = has_children and is_parent_collapsed(root, false) or false
            append_parent_row(out, root, tab, {
                is_current_view = true,
                has_children = has_children,
                collapsed = collapsed,
                child_count = child_count,
            }, pending_of, name_of, flags_of, generating_of)
        end
        if not collapsed then
            for _, loop_row in ipairs(loop_rows) do
                out[#out + 1] = loop_row
            end
            for _, item in ipairs(pending) do
                append_child_row(out, item.entry, tab, { is_current_view = item.is_current })
            end
        end
    end
    -- Group by git worktree only when the rows span at least two distinct
    -- worktrees; otherwise this returns `out` untouched.
    return group_by_worktree(out)
end

-- Turn flags (done / error) -----------------------------------------------------

---@type fun(session: pi.Session)
local fetch_name

--- Per-session turn flags, weak-keyed like the name cache.
---   done:  the agent finished a turn while the session's tab was not current;
---          cleared when the user enters the tab (or a new turn starts).
---   error: the last turn failed; cleared the same way.
---@type table<pi.Session, { done: boolean, error: boolean }>
local flags = setmetatable({}, { __mode = "k" })

---@param session pi.Session
---@return { done: boolean, error: boolean }
local function session_flags(session)
    local f = flags[session]
    if not f then
        f = { done = false, error = false }
        flags[session] = f
    end
    return f
end

--- A new turn starts: the user is about to see fresh activity, so both
--- notifications are consumed.
---@param session pi.Session
function M.on_agent_start(session)
    local f = session_flags(session)
    f.done = false
    f.error = false
end

--- The turn failed (stopReason error, retry exhausted, async prompt error,
--- compaction error). Blinks red until the user looks at the tab.
---@param session pi.Session
function M.mark_error(session)
    session_flags(session).error = true
    M.request_refresh()
end

--- A turn finished. If it ended in error, keep the error flag; otherwise mark
--- the session "done" (green blink) only when the user is looking elsewhere.
---@param session pi.Session
function M.on_agent_end(session)
    local f = session_flags(session)
    if not f.error and session.tab ~= current_tab() then
        f.done = true
    end
    -- A finished turn may have produced the first user message or a backend
    -- name; retry unresolved entries here instead of on every redraw.
    fetch_name(session)
    M.request_refresh()
end

--- A message was finalized. The backend only flushes the session file to disk
--- when the first assistant message completes (earlier entries are buffered),
--- so this is when the first-message fallback becomes readable — well before
--- agent_end on long turns. Retry unresolved names here; resolved entries
--- make this a no-op. The agent_end retry remains as a backstop.
---@param session pi.Session
function M.on_message_end(session)
    fetch_name(session)
end

--- The user is now looking at this session (TabEnter): both notifications are
--- consumed and the dot returns to idle.
---@param session pi.Session
function M.clear_flags(session)
    local f = flags[session]
    if f then
        f.done = false
        f.error = false
    end
    M.request_refresh()
end

-- Name cache ------------------------------------------------------------------

---@param session pi.Session
---@return string?
local function resolve_name(session)
    local entry = name_cache[session]
    if type(entry) ~= "table" then
        return nil
    end
    if entry.name then
        return entry.name --[[@as string]]
    end
    -- While the backend generates a session name, keep the provisional
    -- first-message fallback off the row so the label goes straight from
    -- "(unnamed)" to the generated title — one visible change, not two
    -- (the fallback is pi data, usually similar to the title; the jump is
    -- the flicker this suppresses).
    if title_generating(session) then
        return "(unnamed)"
    end
    if entry.first_message then
        return entry.first_message --[[@as string]]
    end
    return "(unnamed)"
end

--- Ask the backend for the session's display name (and fall back to the first
--- user message from its session file). Successful non-empty results are
--- cached; lifecycle transitions invalidate the cache (M.invalidate).
--- Entries that resolved empty stay retryable — a brand-new session has no
--- sessionName and its file does not exist yet, so the first-message fallback
--- only becomes available after the first turn — but retries happen only on
--- lifecycle hooks (M.on_message_end, M.on_agent_end, invalidation, manual
--- `R`), never on every redraw. While a retry is in flight the resolved
--- "(unnamed)" stays on screen; only the very first fetch shows the pending
--- placeholder.
---@param session pi.Session
fetch_name = function(session)
    local entry = name_cache[session]
    local retryable = entry == nil
        or (type(entry) == "table" and not entry.name and not entry.first_message and not entry.pending)
    if not retryable or not session.rpc:is_running() then
        return
    end
    if type(entry) ~= "table" then
        -- First fetch: show the pending placeholder until the answer arrives.
        name_cache[session] = "pending"
    else
        -- Retry of an empty resolution: keep the row on "(unnamed)" while the
        -- background fetch runs so it does not flicker back to the placeholder.
        entry.pending = true
    end
    local sent = session.rpc:send({ type = "get_state" }, function(res)
        vim.schedule(function()
            local data = res.success and res.data or {}
            local name = type(data.sessionName) == "string" and data.sessionName ~= "" and data.sessionName or false
            ---@type string|false
            local first_message = false
            if not name and type(data.sessionFile) == "string" then
                local info = require("pi.sessions.history").parse(data.sessionFile)
                if info and info.first_message ~= "" then
                    first_message = info.first_message
                end
            end
            local current = name_cache[session]
            if type(current) == "table" and current.name then
                -- A name arrived via session_info_changed while this fetch was
                -- in flight; keep it instead of clobbering it with possibly
                -- stale backend state.
                current.pending = nil
                M.request_refresh()
                return
            end
            name_cache[session] = { name = name, first_message = first_message }
            M.request_refresh()
        end)
    end)
    if not sent then
        if type(entry) == "table" then
            entry.pending = nil
        else
            name_cache[session] = nil
        end
    end
end

--- Drop the cached name for a session (new session, resumed session).
---@param session pi.Session
function M.invalidate(session)
    name_cache[session] = nil
end

--- Backend reports the session name changed (e.g. :PiSessionName).
---@param session pi.Session
---@param name string?
function M.on_session_info_changed(session, name)
    local entry = name_cache[session]
    if type(entry) ~= "table" then
        entry = { name = false, first_message = false }
        name_cache[session] = entry
    end
    entry.name = type(name) == "string" and name ~= "" and name or false
    M.request_refresh()
end

-- Rendering -------------------------------------------------------------------

---@return boolean
local function any_win_visible()
    for _, win in pairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            return true
        end
    end
    return false
end

--- Display width every list window can show in one row. The buffer is shared
--- across tabs, so the row text has to fit the narrowest visible window; no
--- window means no budget (the caller is not painting anything yet).
---@return integer?
--- The row budget, in display columns.
---
--- A row must not be clipped in any window that shows this buffer, so the
--- fallback is the narrowest window. But windows in *other* tabs are not a
--- constraint on this render: a session list left open as a narrow side panel
--- (or a smaller float) in another tab would otherwise squeeze every row of the
--- wide float the user is actually looking at. So the current tab's window,
--- when it shows the list, wins; only when the buffer is not visible in the
--- current tab does the narrowest window decide.
---@return integer?
local function row_width()
    local cur_tab = vim.api.nvim_get_current_tabpage()
    local current
    local narrowest
    for tab, win in pairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            local win_width = vim.api.nvim_win_get_width(win)
            if tab == cur_tab and (not current or win_width > current) then
                current = win_width
            end
            if not narrowest or win_width < narrowest then
                narrowest = win_width
            end
        end
    end
    local width = current or narrowest
    if not width then
        return nil
    end
    return math.max(1, width - ROW_RIGHT_PAD)
end

-- Blink animation -------------------------------------------------------------

local uv = vim.uv or vim.loop
local blink_tick = 0
---@type uv.uv_timer_t?
local blink_timer = nil

--- Spinner animation state (auto-title generation). Drives its own faster
--- timer so the frame rate is not tied to the 500ms dot blink.
local spinner_tick = 0
---@type uv.uv_timer_t?
local spinner_timer = nil

---@return boolean whether any row animates (busy/compacting/done/error)
local function has_animated_row()
    for _, row in ipairs(rows) do
        if is_child_row(row) then
            if row.is_current_view then
                if row.status == "busy" or row.status == "compacting" then
                    return true
                end
            elseif row.error or row.done or row.status == "busy" or row.status == "compacting" then
                return true
            end
        elseif row.status == "busy" or row.status == "compacting" or row.done or row.error then
            return true
        end
    end
    return false
end

---@return boolean whether any row shows the auto-title spinner
local function has_spinner_row()
    for _, row in ipairs(rows) do
        if row.title_generating then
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

--- Run the blink timer only while an animated row is on screen.
local function ensure_blink()
    if not has_animated_row() then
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
            if not any_win_visible() or not has_animated_row() then
                vim.schedule(stop_blink)
                return
            end
            blink_tick = blink_tick + 1
            M._render()
        end)
    )
end

--- Stop the auto-title spinner timer, if running.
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

--- Run the spinner timer only while a title-generating row is on screen.
local function ensure_spinner()
    if not any_win_visible() or not has_spinner_row() then
        stop_spinner()
        return
    end
    if spinner_timer and not spinner_timer:is_closing() then
        return
    end
    spinner_timer = assert(uv.new_timer())
    spinner_timer:start(
        120,
        120,
        vim.schedule_wrap(function()
            if not any_win_visible() or not has_spinner_row() then
                vim.schedule(stop_spinner)
                return
            end
            spinner_tick = spinner_tick + 1
            M._render()
        end)
    )
end

---@type fun()
local refresh_current_markers

--- Rebuild the buffer contents from live session state.
function M._render()
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return
    end

    local Sessions = require("pi.sessions.manager")
    local Attention = require("pi.attention")
    local sessions = Sessions.list()

    rows = M.build_rows(sessions, function(session)
        -- Per session, never per tab: see Attention.session_kinds.
        return Attention.session_kinds(session)
    end, function(session)
        local name = resolve_name(session)
        -- A dead process will never answer the name fetch; stop showing the
        -- pending placeholder for it.
        if name == nil and not session.rpc:is_running() then
            return "(unnamed)"
        end
        return name
    end, function(session)
        return flags[session] or { done = false, error = false }
    end, function(session)
        return title_generating(session)
    end)

    ---@type string[]
    local lines = {}
    ---@type table<integer, integer[][]>
    local line_chunks = {}
    local width = row_width()
    for i, row in ipairs(rows) do
        local line, chunks = M.format_line(row, blink_tick, width)
        lines[i] = line
        line_chunks[i] = chunks
        row.marker_col = chunks[1][1] + 1
        row.marker_len = chunks[1][2] - chunks[1][1]
    end
    if #lines == 0 then
        lines = { "  (no active sessions)" }
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for lnum, chunks in ipairs(line_chunks) do
        for _, chunk in ipairs(chunks) do
            pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, chunk[1], {
                end_col = chunk[2],
                hl_group = chunk[3],
                -- below the window-local current-tab match (priority 20)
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

    -- Kick off the initial name fetch only; resolved entries (including
    -- empty "(unnamed)" ones) are re-checked on lifecycle hooks, not redraws.
    for _, row in ipairs(rows) do
        if row.session and name_cache[row.session] == nil then
            fetch_name(row.session)
        end
    end

    ensure_blink()
    ensure_spinner()
    refresh_current_markers()
end

--- Window-local "you are here" marker: a background under the dot cell of the
--- row whose session lives in the window's tab. The buffer is shared across
--- tabs but matches are window-local, so every tab marks its own session.
---@type table<integer, integer> matchaddpos id per list window
local current_matches = {}

refresh_current_markers = function()
    for tab, win in pairs(wins) do
        local old_id = current_matches[win]
        if old_id and vim.api.nvim_win_is_valid(win) then
            pcall(vim.fn.matchdelete, old_id, win)
        end
        current_matches[win] = nil
        if vim.api.nvim_win_is_valid(win) then
            for lnum, row in ipairs(rows) do
                if row.tab == tab and row.is_current_view then
                    -- Current-tab marker: blue overlay on the focused session dot
                    -- (parent or child). Steady while idle; blinks while busy.
                    local markable = (row.status == "idle" or row.status == "busy" or row.status == "compacting")
                        and row.attention == 0
                        and not row.done
                        and not row.error
                    local marker_on = row.status == "idle" or blink_tick % 2 == 0
                    if markable and marker_on then
                        local col = row.marker_col or 3
                        local len = row.marker_len or 1
                        local ok, id = pcall(vim.api.nvim_win_call, win, function()
                            return vim.fn.matchaddpos("PiSessionsListCurrent", { { lnum, col, len } }, 20)
                        end)
                        if ok then
                            current_matches[win] = id
                        end
                    end
                    break
                end
            end
        end
    end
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

-- Help overlay (?) -------------------------------------------------------------

--- Shortcuts shown by the help overlay: { key(s), description } pairs.
---@type [string, string][]
local HELP_ENTRIES = {
    { "<CR>, o", "Switch to / open the session in chat" },
    { "a, i", "Open the session and type at its prompt's end" },
    { "r", "Rename the session under the cursor" },
    { "s", "Show this session's stats (:PiSessionStats)" },
    { "c", "Compact this session in the background" },
    { "d", "Review this session's changed files (:PiDiff)" },
    { "f", "Fork this session from a past message (:PiFork)" },
    { "C", "Clone this session (:PiClone)" },
    { "t", "Navigate this session's tree (:PiTree)" },
    { "p", "Preview session (read-only viewer)" },
    { "o, p on loop row", "Preview the loop's current/latest round (read-only)" },
    { "<CR> on loop row", "Open Loop Console" },
    { "x", "Close sub-session, session tab, or worktree group" },
    { "n", "New session in this checkout (new tab)" },
    { "N", "New worktree or main checkout (new tab)" },
    { "<Tab>, za", "Fold / unfold worktree groups and sub-sessions" },
    { "zM, zR", "Collapse / expand all groups and sub-sessions" },
    { "H", "Toggle hidden / prior-conversation sub-sessions (all sessions)" },
    { "h", "Toggle hidden / prior-conversation sub-sessions of this session" },
    { "R", "Refresh the list" },
    { "S", "Sync the tabline to this list's order" },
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

--- Toggle the help overlay listing the session list shortcuts. The float
--- never takes focus and closes automatically with its list window.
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
        title = " session list ",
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

-- Buffer & windows ------------------------------------------------------------

--- Find the live session owning a row's tab.
---@param tab pi.TabId
---@return pi.Session?
local function session_for_tab(tab)
    local Sessions = require("pi.sessions.manager")
    for _, session in ipairs(Sessions.list()) do
        if session.tab == tab then
            return session
        end
    end
    return nil
end

-- Closing rows (x) -------------------------------------------------------------

--- Confirmation switch of one `x` close scope (`sessions_list.confirm_close_*`).
---@param kind "child"|"session"|"group"
---@return boolean confirm
local function close_needs_confirm(kind)
    local cfg = Config.options.sessions_list or {}
    if kind == "child" then
        return cfg.confirm_close_child ~= false
    end
    if kind == "group" then
        return cfg.confirm_close_group ~= false
    end
    return cfg.confirm_close_session ~= false
end

--- Close one tabpage, restoring the previously focused tab when it survives.
---
--- Refuses the last tab (`:tabclose` raises E784) and reports `false` when
--- Neovim itself refuses the close (a modified buffer without 'hidden', another
--- window in use, ...): the caller has already stopped the session, so the tab is
--- simply kept.
---@param tab pi.TabId?
---@return boolean closed
local function close_tab(tab)
    if type(tab) ~= "number" or not vim.api.nvim_tabpage_is_valid(tab) then
        return false
    end
    if #vim.api.nvim_list_tabpages() <= 1 then
        return false
    end
    local focus = vim.api.nvim_get_current_tabpage()
    if not pcall(vim.api.nvim_set_current_tabpage, tab) then
        return false
    end
    local closed = pcall(vim.cmd, "tabclose")
    if focus ~= tab and vim.api.nvim_tabpage_is_valid(focus) then
        pcall(vim.api.nvim_set_current_tabpage, focus)
    end
    return closed
end

--- Stop the given sessions' RPC processes and close their PiTab.
---
--- Stopping goes through `Sessions.close_session`, so the process is killed, the
--- session unregisters and an *owned* worktree is released exactly as `:PiStop`
--- does. The session file stays on disk. Sub-session processes of a closed parent
--- keep running — closing a tab has never stopped them.
---@param targets { sessions: pi.Session[], tab: pi.TabId? }[]
local function close_targets(targets)
    local Sessions = require("pi.sessions.manager")
    local stopped = {}
    local closed, kept = 0, 0
    for _, target in ipairs(targets) do
        for _, session in ipairs(target.sessions) do
            if not stopped[session] then
                stopped[session] = true
                Sessions.close_session(session)
            end
        end
        local tab = target.tab
        if type(tab) == "number" and vim.api.nvim_tabpage_is_valid(tab) then
            if close_tab(tab) then
                closed = closed + 1
            else
                kept = kept + 1
            end
        end
    end
    if kept > 0 then
        require("pi.notify").info(
            string.format("Closed %d session(s); kept %d tab(s) (last tab or unsaved buffer)", closed, kept)
        )
    end
end

--- Sessions a session row's close action covers, and the tab that shows it.
---
--- Normally the row's own session and its own tab. A row shown while the tab
--- views one of its sub-sessions carries the *parent* session with the child
--- view's tab, which runs that child: both processes belong to the closed PiTab.
---@param row pi.SessionsListRow
---@return pi.Session[] sessions
---@return pi.TabId? tab
local function session_close_target(row)
    local sessions, seen = {}, {}
    local function add(session)
        if session and not seen[session] then
            seen[session] = true
            sessions[#sessions + 1] = session
        end
    end
    add(row.session)
    local tab = row.tab
    if type(tab) == "number" and vim.api.nvim_tabpage_is_valid(tab) then
        add(session_for_tab(tab))
    else
        tab = nil
    end
    return sessions, tab
end

--- PiTabs of one worktree group: one entry per live session in that checkout.
---
--- Membership is the checkout, not the rendered rows: a folded group renders no
--- member rows while its live sessions still have to answer for the close. A tab
--- viewing a sub-session is listed under its parent's row, so it belongs to the
--- parent's checkout, and its parent process is stopped with it.
---@param group_id string?
---@return { sessions: pi.Session[], tab: pi.TabId? }[]
local function group_close_targets(group_id)
    local targets = {}
    if type(group_id) ~= "string" or group_id == "" then
        return targets
    end
    local Sessions = require("pi.sessions.manager")
    for _, session in ipairs(Sessions.list()) do
        local root = session
        if session.view_parent_id then
            root = Sessions.get_by_id(session.view_parent_id) or session
        end
        local info = TabOrder.worktree_of(root)
        if info and info.path == group_id then
            local sessions = { session }
            if root ~= session then
                sessions[#sessions + 1] = root
            end
            targets[#targets + 1] = { sessions = sessions, tab = session.attached_tab or session.tab }
        end
    end
    return targets
end

--- Ask for confirmation (`sessions_list.confirm_close_*`) and run `fn` on yes.
---@param kind "child"|"session"|"group"
---@param opts { title: string, message: string }
---@param fn fun()
local function confirm_close(kind, opts, fn)
    if not close_needs_confirm(kind) then
        fn()
        return
    end
    require("pi.ui.dialog").confirm(opts, function(confirmed)
        if confirmed then
            fn()
        end
    end)
end

--- `x`: close what is under the cursor.
---
--- A sub-session row closes that child's RPC process (never a tab: children run
--- detached), a session row closes its PiTab — the process stops and the tabpage
--- closes — and a worktree group header closes every PiTab in that checkout.
---
--- Each scope has its own confirmation switch (`sessions_list.confirm_close_child`,
--- `confirm_close_session`, `confirm_close_group`; all on by default), so declining
--- closes nothing.
local function close_under_cursor()
    local row = rows[vim.api.nvim_win_get_cursor(0)[1]]
    if not row then
        return
    end
    local Notify = require("pi.notify")

    if row.loop_group then
        Notify.info("Loop rows are managed in the Loop Console; stop the loop there")
        return
    end

    if row.depth and row.depth > 0 then
        local child_id = row.child_id
        if type(child_id) ~= "string" or child_id == "" then
            return
        end
        confirm_close("child", {
            title = "Close sub-session",
            message = string.format(
                "Stop the RPC process of '%s'? Its session file stays on disk and the child can be revived later.",
                row.name or child_id
            ),
        }, function()
            require("pi.subsessions").close(child_id)
        end)
        return
    end

    if row.is_group then
        local targets = group_close_targets(row.group_id)
        if #targets == 0 then
            Notify.info("No live session in this worktree group")
            return
        end
        confirm_close("group", {
            title = "Close worktree group",
            message = string.format(
                "Close all %d π tab(s) in '%s'? Their processes stop and their tabpages close; session files stay on disk and owned worktrees are released as :PiStop does (their sub-sessions keep running).",
                #targets,
                row.worktree or row.group_id or "this checkout"
            ),
        }, function()
            close_targets(targets)
        end)
        return
    end

    local sessions, tab = session_close_target(row)
    if #sessions == 0 and tab == nil then
        return
    end
    confirm_close("session", {
        title = "Close session",
        message = string.format(
            "Close the π tab of '%s'? Its process stops and its tabpage closes; the session file stays on disk (resume it with :PiResume) and its sub-sessions keep running.",
            row.name or (row.session and row.session.id) or "this session"
        ),
    }, function()
        close_targets({ { sessions = sessions, tab = tab } })
    end)
end

--- Row and session under the cursor. nil, nil when the row is gone, its tab
--- is no longer valid, or the tab holds no live session.
---@return pi.SessionsListRow?, pi.Session?
local function row_session_under_cursor()
    local lnum = vim.api.nvim_win_get_cursor(0)[1]
    local row = rows[lnum]
    if not row then
        return nil, nil
    end
    if row.session then
        return row, row.session
    end
    if row.tab and vim.api.nvim_tabpage_is_valid(row.tab) then
        return row, session_for_tab(row.tab)
    end
    return row, nil
end

---@param row pi.SessionsListRow
---@param session pi.Session?
---@return boolean handled
local function open_loop_console_for_row(row, session)
    local Notify = require("pi.notify")
    local ok, Console = pcall(require, "pi.ui.loop_console")
    if not ok or type(Console) ~= "table" or type(Console.open) ~= "function" then
        Notify.warn("Loop Console is unavailable")
        return true
    end
    local target = session or row.session
    if not target then
        Notify.warn("Cannot open Loop Console: the parent session is not running")
        return true
    end
    local call_ok, err = pcall(Console.open, target, { loop_id = row.loop_id })
    if not call_ok then
        Notify.warn("Failed to open Loop Console: " .. tostring(err))
    end
    return true
end

--- Jump to the tab of the session under the cursor and focus its chat.
--- Returns false without side effects when the row is stale (no session,
--- no tab, or a tabpage that no longer exists) so callers can no-op.
---@param at_end boolean?
---@return boolean jumped
local function jump_under_cursor(at_end)
    local row, session = row_session_under_cursor()
    if not row then
        return false
    end
    if row.loop_group then
        return open_loop_console_for_row(row, session)
    end
    local Subsessions = require("pi.subsessions")
    local Sessions = require("pi.sessions.manager")
    local target_tab = row.tab or vim.api.nvim_get_current_tabpage()

    if row.is_tree_parent and row.session then
        if vim.api.nvim_get_current_tabpage() ~= target_tab and vim.api.nvim_tabpage_is_valid(target_tab) then
            vim.api.nvim_set_current_tabpage(target_tab)
        end
        Subsessions.switch_to_parent(function(ok, err)
            if ok then
                local parent = Sessions.get_for_tab(target_tab)
                if parent and parent.chat then
                    if at_end then
                        parent.chat:ensure_shown_and_focus_prompt_at_end()
                    else
                        parent.chat:ensure_shown_and_focus_prompt()
                    end
                end
            elseif err then
                require("pi.notify").error(err)
            end
        end)
        return true
    end

    if row.depth and row.depth > 0 and row.child_id then
        Subsessions.switch_to(row.child_id, function(ok, err)
            if ok then
                local child = Sessions.get_for_tab(target_tab)
                if child and child.chat then
                    if at_end then
                        child.chat:ensure_shown_and_focus_prompt_at_end()
                    else
                        child.chat:ensure_shown_and_focus_prompt()
                    end
                end
            elseif err then
                require("pi.notify").error(err)
            end
        end, { tab = target_tab })
        return true
    end
    if not row.tab or not session then
        return false
    end
    if not vim.api.nvim_tabpage_is_valid(row.tab) then
        return false
    end
    vim.api.nvim_set_current_tabpage(row.tab)
    if at_end then
        session.chat:ensure_shown_and_focus_prompt_at_end()
    else
        session.chat:ensure_shown_and_focus_prompt()
    end
    return true
end

--- Rename the session under the cursor: prompt for a display name and send it
--- to that session's backend (works for any listed session, not just the
--- current tab's). The backend's session_info_changed event updates the row
--- via M.on_session_info_changed.
local function rename_under_cursor()
    local row, session = row_session_under_cursor()
    if not row or row.loop_group or not session then
        return
    end
    local Notify = require("pi.notify")
    if not session.rpc:is_running() then
        Notify.warn("Cannot rename: the session process is not running")
        return
    end
    local entry = name_cache[session]
    local current = type(entry) == "table" and entry.name or ""
    require("pi.ui.dialog").input({ title = "Session Name", default = current }, function(value)
        if not value or value == "" then
            return
        end
        session.rpc:send({ type = "set_session_name", name = value }, function(res)
            vim.schedule(function()
                if not res.success then
                    Notify.error("Failed to set session name: " .. (res.error or "unknown error"))
                end
            end)
        end)
    end)
end

--- Show the stats dashboard for the session under the cursor (:PiSessionStats
--- data — tokens, cost, context — in a dialog float, without leaving the
--- list). Works for any listed session, not just the current tab's, same as
--- the rename key.
local function stats_under_cursor()
    local row, session = row_session_under_cursor()
    if not row or row.loop_group or not session then
        return
    end
    local Notify = require("pi.notify")
    if not session.rpc:is_running() then
        Notify.warn("Cannot show stats: the session process is not running")
        return
    end
    require("pi").session_stats(session)
end

--- Compact the session under the cursor: send the compact command straight to
--- that session's backend, without leaving the list — the compaction runs in
--- the background and the row's status dot switches to the compacting state.
--- Works for any listed session, not just the current tab's, same as the
--- rename key.
local function compact_under_cursor()
    local row, session = row_session_under_cursor()
    if not row or row.loop_group or not session then
        return
    end
    local Notify = require("pi.notify")
    if not session.rpc:is_running() then
        Notify.warn("Cannot compact: the session process is not running")
        return
    end
    require("pi").compact(nil, session)
end

--- Open the diff review for the session under the cursor (:PiDiff data — the
--- combined git diff of the session's changed files), without leaving the
--- list. Works for any listed session, not just the current tab's, same as
--- the rename key.
local function diff_under_cursor()
    local row, session = row_session_under_cursor()
    if not row or row.loop_group or not session then
        return
    end
    local Notify = require("pi.notify")
    if not session.rpc:is_running() then
        Notify.warn("Cannot review diff: the session process is not running")
        return
    end
    require("pi").diff_review(session)
end

--- Fork / clone / tree actions: jump to the target session's tab first, then
--- run the module entry — Sessions.get() resolves to the target session, so
--- the pickers, prefill and streaming guards all run unchanged against it
--- (the interplay is chat-centered, so being on that session's tab is the
--- right UX).
local function fork_under_cursor()
    local row, session = row_session_under_cursor()
    if not row or row.loop_group or not session then
        return
    end
    if not jump_under_cursor() then
        return
    end
    require("pi").fork()
end

local function clone_under_cursor()
    local row, session = row_session_under_cursor()
    if not row or row.loop_group or not session then
        return
    end
    if not jump_under_cursor() then
        return
    end
    require("pi").clone()
end

local function tree_under_cursor()
    local row, session = row_session_under_cursor()
    if not row or row.loop_group or not session then
        return
    end
    if not jump_under_cursor() then
        return
    end
    require("pi").tree()
end

--- Worktree label a previewed row hands to the viewer: the row's own badge
--- first (a sub-session's *assigned* checkout), else the checkout its worktree
--- group is listed under — a parent row inside a group deliberately does not
--- repeat the name in its subtitle, and the group header is not part of the
--- preview.
---
--- Only a *linked* worktree is named: a row in the repository's main checkout
--- gets no badge, exactly like the chat title's (the group header for that
--- partition still shows the project name).
---@param row pi.SessionsListRow
---@return string?
local function row_worktree_label(row)
    if type(row.worktree) == "string" and row.worktree ~= "" then
        return row.worktree
    end
    local group = row.group_id
    if type(group) ~= "string" or group == "" then
        return nil
    end
    -- Cached per directory (`TabOrder.detect`): one filesystem read on the
    -- keypress, never a git subprocess.
    local info = TabOrder.detect(group)
    if type(info) ~= "table" or info.kind ~= "linked" then
        return nil
    end
    return type(info.name) == "string" and info.name ~= "" and info.name or nil
end

--- Preview the session under the cursor in the read-only sub-session viewer.
--- Works on any row: parent/tab rows and sub-session rows alike. The row's
--- already-resolved display name is forwarded so the viewer titles its float
--- with it (parent rows have no manifest entry to read a name from), and the
--- live session's id is preferred over the render-time `session_id` because it
--- is the freshest value and survives the tmp-N → real-id migration
--- (manager.migrate_session_id); `session_id` stays as a fallback for rows
--- whose session object is already gone.
---
--- The row's worktree label travels along so the viewer can badge the checkout
--- in its footer: a child row carries the checkout it was *assigned*, a parent
--- row the one its group is listed under (its own subtitle omits it — the header
--- above carries it — so the viewer footer is the only place inside the float
--- that answers "which checkout did this conversation run in").
---@param round any
---@return boolean
local function loop_round_has_transcript(round)
    if type(round) ~= "table" then
        return false
    end
    local file = round.round_session_file or round.session_file
    local id = round.round_session_id or round.session_id or round.id
    return (type(file) == "string" and file ~= "") or (type(id) == "string" and id ~= "")
end

---@param candidate any
---@param fallback any
---@return string?
local function loop_text_field(candidate, fallback)
    for _, value in ipairs({ candidate, fallback }) do
        if type(value) == "string" and value ~= "" then
            return value
        end
    end
    return nil
end

--- Preview a loop row's current/latest round in the read-only viewer.
--- Prefers the read-only loop projection (`Loop.view(session, loop_id)` ->
--- `current_round` / `latest_round`, a normalized round descriptor that also
--- survives manifest `keep_rounds` trimming), and falls back to
--- `Loop.rounds` / the loop snapshot when the projection is unavailable.
--- Reports info when no transcript is available yet.
---@param row pi.SessionsListRow
---@param session pi.Session?
---@return nil
local function preview_loop_round(row, session)
    local Notify = require("pi.notify")
    local loop_id = type(row.loop_id) == "string" and row.loop_id ~= "" and row.loop_id or nil
    if not loop_id then
        Notify.info("No round transcript available for this loop yet")
        return
    end
    local target = session or row.session
    local round = nil
    local snapshot = nil
    local ok_loop, Loop = pcall(require, "pi.loop")
    if ok_loop and type(Loop) == "table" and target then
        if type(Loop.view) == "function" then
            local ok_view, view = pcall(Loop.view, target, loop_id)
            if ok_view and type(view) == "table" then
                for _, candidate in ipairs({ view.current_round, view.latest_round }) do
                    if loop_round_has_transcript(candidate) then
                        round = candidate
                        break
                    end
                end
            end
        end
        if not round and type(Loop.rounds) == "function" then
            local ok_rounds, rounds = pcall(Loop.rounds, target, loop_id)
            if ok_rounds and type(rounds) == "table" then
                for _, candidate in ipairs(rounds) do
                    if loop_round_has_transcript(candidate) then
                        round = candidate
                        break
                    end
                end
            end
        end
        if not round and type(Loop.list) == "function" then
            local ok_list, list = pcall(Loop.list, target)
            if ok_list and type(list) == "table" then
                for _, item in ipairs(list) do
                    if type(item) == "table" and item.id == loop_id then
                        snapshot = item
                        break
                    end
                end
            end
        end
    end
    if not round then
        snapshot = snapshot or {}
        local descriptor = {
            loop_id = loop_id,
            title = loop_text_field(snapshot.title, row.loop_title),
            iteration = snapshot.iterations or row.loop_iterations,
            max_iterations = tonumber(row.loop_max_iterations),
            status = loop_text_field(snapshot.round_status, row.loop_round_status),
            round_session_id = loop_text_field(snapshot.round_session_id, row.loop_round_session_id),
            round_session_file = loop_text_field(snapshot.round_session_file, row.loop_round_session_file),
            session_id = loop_text_field(snapshot.round_session_id, row.loop_round_session_id),
            session_file = loop_text_field(snapshot.round_session_file, row.loop_round_session_file),
            workspace = loop_text_field(snapshot.workspace, row.loop_workspace),
            model = snapshot.model or row.loop_model,
            thinking_level = loop_text_field(snapshot.thinking_level, row.loop_thinking_level),
        }
        if loop_round_has_transcript(descriptor) then
            round = descriptor
        end
    end
    if not round then
        Notify.info("No round transcript available for this loop yet")
        return
    end
    local ok_viewer, Viewer = pcall(require, "pi.ui.subsession_viewer")
    if not ok_viewer or type(Viewer) ~= "table" or type(Viewer.open_round) ~= "function" then
        Notify.warn("Preview unavailable: the sub-session viewer is not loaded")
        return
    end
    -- Normalize the projection descriptor with the row's scope hints without
    -- overwriting fields the projection already provides.
    local descriptor = {}
    for key, value in pairs(round) do
        descriptor[key] = value
    end
    if type(descriptor.loop_id) ~= "string" or descriptor.loop_id == "" then
        descriptor.loop_id = loop_id
    end
    if descriptor.title == nil and row.loop_title ~= nil then
        descriptor.title = row.loop_title
    end
    if descriptor.iteration == nil and row.loop_iterations ~= nil then
        descriptor.iteration = row.loop_iterations
    end
    if descriptor.workspace == nil and row.loop_workspace ~= nil then
        descriptor.workspace = row.loop_workspace
    end
    if descriptor.model == nil and row.loop_model ~= nil then
        descriptor.model = row.loop_model
    end
    if descriptor.thinking_level == nil and row.loop_thinking_level ~= nil then
        descriptor.thinking_level = row.loop_thinking_level
    end
    local cwd = (session and session.cwd) or (target and target.cwd) or row.loop_workspace
    -- Every round of this loop, so the preview can page with `[r` / `]r`.
    ---@type table[]|nil
    local rounds = nil
    if type(Loop) == "table" and type(Loop.rounds) == "function" and target ~= nil then
        local ok_rounds, list = pcall(Loop.rounds, target, loop_id)
        if ok_rounds and type(list) == "table" then
            rounds = list
        end
    end
    Viewer.open_round(descriptor, { cwd = cwd, rounds = rounds })
end

--- Preview the session under the cursor in the read-only sub-session viewer.
--- Works on any row: parent/tab rows and sub-session rows alike. A loop group
--- row previews its latest round through `open_round` instead.
---@return nil
local function preview_under_cursor()
    local row, session = row_session_under_cursor()
    if not row then
        return
    end
    if row.loop_group then
        preview_loop_round(row, session)
        return
    end
    local id = row.child_id or (session and session.id) or row.session_id
    if not id then
        return
    end
    -- The row's session knows which workspace owns its manifest row (a child
    -- carries its parent's workspace), so the viewer does not have to search.
    local workspace = session and require("pi.subsessions.manifest").workspace(session) or nil
    require("pi.ui.subsession_viewer").open(id, {
        name = row.name,
        cwd = workspace,
        worktree = row_worktree_label(row),
    })
end

--- `o`: open the row under the cursor. A loop group row previews its
--- current/latest round read-only (the same path as `p`); ordinary rows keep
--- the original open/jump behavior and `<CR>` keeps opening the Loop Console.
---@return nil
local function open_under_cursor()
    local row, session = row_session_under_cursor()
    if not row then
        return
    end
    if row.loop_group then
        preview_loop_round(row, session)
        return
    end
    jump_under_cursor()
end

--- Checkout path a row belongs to: the worktree group the row is listed under
--- (`group_id` is set on a group header and on every member row, the main
--- checkout partition included), else the row session's detected worktree,
--- else its cwd.
---
--- A sub-session row never answers with the checkout it was *assigned*: that
--- checkout is borrowed, not owned, while every consumer of this path (`n` opens
--- a fresh session in it, `N` creates a worktree from it) treats it as an owned
--- top-level checkout a session may later close and delete. The assigned
--- worktree is shown on the row (and `apply` / `ship` target it); `n` / `N` keep
--- acting on the workspace the row hangs under — its parent's workspace, which
--- is what this returned before assignments existed.
---@param row pi.SessionsListRow?
---@return string?
function M.row_checkout(row)
    if not row then
        return nil
    end
    if type(row.group_id) == "string" and row.group_id ~= "" then
        return row.group_id
    end
    if row.depth and row.depth > 0 then
        local session = row.session
        if not session then
            return nil
        end
        -- `manifest_cwd` is the parent workspace the child's rows are owned by,
        -- even when the child process runs in an assigned checkout.
        local Manifest = require("pi.subsessions.manifest")
        local workspace = Manifest.workspace(session)
        local assigned = type(session.assigned_worktree) == "table" and session.assigned_worktree.path or nil
        if type(workspace) == "string" and type(assigned) == "string" and assigned ~= "" then
            if workspace == assigned or vim.fn.resolve(workspace) == vim.fn.resolve(assigned) then
                -- The only workspace known *is* the borrowed checkout: offer
                -- nothing rather than hand it to an owning command.
                return nil
            end
        end
        return workspace
    end
    local worktree = row.session and row.session.worktree
    if type(worktree) == "table" and type(worktree.path) == "string" and worktree.path ~= "" then
        return worktree.path
    end
    local cwd = row.session and row.session.cwd
    if type(cwd) == "string" and cwd ~= "" then
        return cwd
    end
    return nil
end

--- Tabpage a session opened in `checkout` belongs after, so its tab stays
--- with the rest of that worktree's tabs: the list prints a worktree's rows as
--- one contiguous block, while `tabnew` always appends at the end of the
--- tabline, so a session opened in a group whose tabs are not the last ones
--- would land behind every other checkout's tabs.
---
--- `pi.sessions.tab_order` owns the answer: it is the same model the rows are
--- grouped by, so the anchor cannot disagree with what the list shows — and it is
--- computed from the live sessions, not from the last render, so a list that was
--- never opened (or was last rendered flat) cannot change where the tab lands.
--- The anchor is the block's last tab, from the tabline; a checkout with no block
--- yet is inserted before the trailing ungrouped rows.
---
--- nil when nothing should move: a flat list keeps tabline order (appending is
--- already correct), and a checkout with no sibling block has no anchor.
---@param checkout string? checkout path resolved from the row (`M.row_checkout`)
---@return pi.TabId?
function M.tab_anchor(checkout)
    return TabOrder.anchor(checkout)
end

--- Open a fresh π session in a new tab rooted at the checkout under the cursor
--- (the `n` key). Works on a worktree group header, on any row inside a group
--- and on a row of the main-checkout partition alike, so the main checkout is
--- reached through its group id (grouped list) or the row session's cwd (flat
--- list). The list stays open: a created session refreshes it through the
--- normal session events.
local function new_session_in_checkout_under_cursor()
    local row = rows[vim.api.nvim_win_get_cursor(0)[1]]
    if not row then
        return
    end
    local Notify = require("pi.notify")
    local path = M.row_checkout(row)
    if not path then
        Notify.warn("Cannot open a new session: this row has no checkout")
        return
    end
    if vim.fn.isdirectory(path) == 0 then
        Notify.warn("Cannot open a new session: " .. vim.fn.fnamemodify(path, ":~") .. " no longer exists")
        return
    end
    local ok, WorktreeSession = pcall(require, "pi.worktree_session")
    if not ok or type(WorktreeSession) ~= "table" or type(WorktreeSession.open_existing) ~= "function" then
        Notify.warn("Cannot open a new session: checkout support is unavailable")
        return
    end
    -- `open_existing` reports its own failures (bad target, busy tab, spawn
    -- errors), so no callback is needed here. It also accepts the main
    -- checkout and plain directories, not just linked worktrees. `tab_after`
    -- keeps the tab next to the rest of the row's worktree group instead of at
    -- the end of the tabline.
    WorktreeSession.open_existing({ cwd = path, tab_after = M.tab_anchor(path) })
end

--- Label the `N` picker shows for one existing worktree: name · ~/path ·
--- branch (or `detached`). The label is display only — the entry's own `path`
--- is what the picker opens, so a worktree git manages outside the
--- repository's worktree root (`Worktree.worktrees_root`) is reachable just like
--- a pi-created one.
---@param entry pi.WorktreeListEntry
---@return string
local function worktree_pick_label(entry)
    local name = type(entry.name) == "string" and entry.name ~= "" and entry.name or vim.fs.basename(entry.path)
    local parts = { name }
    if type(entry.path) == "string" and entry.path ~= "" then
        parts[#parts + 1] = vim.fn.fnamemodify(entry.path, ":~")
    end
    local branch = type(entry.branch) == "string" and entry.branch or ""
    if branch ~= "" then
        parts[#parts + 1] = branch
    elseif entry.detached then
        parts[#parts + 1] = "detached"
    end
    return table.concat(parts, " · ")
end

--- Main checkout marker of the `N` picker label. `git worktree list` omits the
--- main work tree, so its row is built from the repository root and spelled out;
--- otherwise it would be indistinguishable from a linked worktree that happens
--- to carry the repository's name.
local MAIN_CHECKOUT_LABEL = "main checkout"

--- Label of the main checkout row: name · ~/path · `main checkout`.
---@param repo_root string
---@return string
local function main_checkout_pick_label(repo_root)
    return table.concat({
        vim.fs.basename(repo_root),
        vim.fn.fnamemodify(repo_root, ":~"),
        MAIN_CHECKOUT_LABEL,
    }, " · ")
end

--- Picker entry that switches from an existing checkout to the name input.
local NEW_WORKTREE_CHOICE = "New worktree…"

--- Start a session in an already existing directory through
--- `pi.worktree_session.open_existing` (a linked worktree becomes worktree
--- metadata, the main checkout an ordinary session there). Reports its own
--- failures, so no callback is needed here.
---@param opts pi.WorktreeOpenOpts
---@return boolean started false when checkout support is unavailable (warned)
local function open_checkout(opts)
    local Notify = require("pi.notify")
    local ok, WorktreeSession = pcall(require, "pi.worktree_session")
    if not ok or type(WorktreeSession) ~= "table" or type(WorktreeSession.open_existing) ~= "function" then
        Notify.warn("Cannot open a session: checkout support is unavailable")
        return false
    end
    WorktreeSession.open_existing(opts)
    return true
end

--- Open a fresh π session in the repository the row under the cursor belongs
--- to (the `N` key): pick the **main checkout** or an existing worktree of that
--- repository, or create a new worktree by name. The row's checkout and its
--- repository root are snapshotted at keypress, before the asynchronous
--- enumeration, so a cursor move (or a tab switch) while git runs cannot
--- retarget the session to another repository.
local function new_worktree_under_cursor()
    local row = rows[vim.api.nvim_win_get_cursor(0)[1]]
    local Notify = require("pi.notify")
    local checkout = M.row_checkout(row)
    if not checkout then
        Notify.warn("Cannot create a worktree: this row has no checkout")
        return
    end
    if vim.fn.isdirectory(checkout) == 0 then
        Notify.warn("Cannot create a worktree: " .. vim.fn.fnamemodify(checkout, ":~") .. " no longer exists")
        return
    end
    local loaded, Worktree = pcall(require, "pi.worktree")
    if not loaded or type(Worktree) ~= "table" or type(Worktree.detect) ~= "function" then
        Notify.warn("Cannot create a worktree: worktree support is unavailable")
        return
    end
    local info = Worktree.detect(checkout)
    local repo_root = type(info) == "table" and info.repo_root or nil
    if type(repo_root) ~= "string" or repo_root == "" then
        Notify.warn(
            "Cannot create a worktree: " .. vim.fn.fnamemodify(checkout, ":~") .. " is not inside a git repository"
        )
        return
    end

    --- Create `name` in the snapshotted repository; nil / blank cancels.
    ---@param name string?
    local function create(name)
        name = type(name) == "string" and vim.trim(name) or ""
        if name == "" then
            return
        end
        if type(Worktree.validate_name) == "function" then
            local valid, err = Worktree.validate_name(name)
            if not valid then
                Notify.warn(err or ("Cannot create a worktree: invalid name " .. name))
                return
            end
        end
        open_checkout({ name = name, repo_cwd = repo_root, create = true })
    end

    local function ask_name()
        require("pi.ui.dialog").input({
            title = "New worktree in " .. vim.fn.fnamemodify(repo_root, ":~"),
        }, create)
    end

    -- Without an enumerator there is nothing to pick from: straight to the
    -- name input. Enumeration failures (not a repository, git error) warn
    -- instead of falling back to the input, so an unusable repository does
    -- not invite a doomed create.
    if type(Worktree.list) ~= "function" then
        ask_name()
        return
    end
    Worktree.list(repo_root, function(entries, err)
        vim.schedule(function()
            if err or type(entries) ~= "table" then
                Notify.warn("Cannot list worktrees: " .. tostring(err or "unknown error"))
                return
            end
            ---@type table<string, { path: string }>
            local by_label = {}
            ---@type string[]
            local options = {}
            -- The main checkout comes first: `git worktree list` never reports
            -- it, so without this row there is no way to reach the project's
            -- own checkout from the picker — only its worktrees.
            if vim.fn.isdirectory(repo_root) == 1 then
                local label = main_checkout_pick_label(repo_root)
                by_label[label] = { path = repo_root }
                options[#options + 1] = label
            end
            for _, entry in ipairs(entries) do
                local path = type(entry) == "table" and entry.path or nil
                -- Gone checkouts cannot be opened. A main-checkout record, when
                -- a caller hands one in, was already covered above.
                if type(path) == "string" and path ~= "" and entry.missing ~= true and entry.kind ~= "main" then
                    if vim.fs.normalize(path) ~= vim.fs.normalize(repo_root) then
                        local label = worktree_pick_label(entry)
                        if not by_label[label] then
                            by_label[label] = entry
                            options[#options + 1] = label
                        end
                    end
                end
            end
            if #options == 0 then
                -- The repository root vanished while git ran: nothing to open,
                -- so behave like the pre-main-checkout picker and ask for a name.
                ask_name()
                return
            end
            options[#options + 1] = NEW_WORKTREE_CHOICE
            require("pi.ui.dialog").select(
                { title = "Worktree", options = options, kind = "pi-worktree" },
                function(choice)
                    if type(choice) ~= "string" or choice == "" then
                        return
                    end
                    if choice == NEW_WORKTREE_CHOICE then
                        ask_name()
                        return
                    end
                    local entry = by_label[choice]
                    if entry then
                        -- Same as `n`: an existing checkout already listed under
                        -- its own worktree group takes the tab next to its
                        -- siblings, not at the end of the tabline.
                        open_checkout({ cwd = entry.path, tab_after = M.tab_anchor(entry.path) })
                    end
                end
            )
        end)
    end)
end

--- Reorder the tabline into this list's order (`S` / `:PiSessionsSync`) and
--- report how many tabs moved.
---
--- Explicit only: Neovim has no event for a user `:tabmove`, so an automatic pass
--- could not tell a deliberate reorder from drift and would keep snapping tabs
--- back under the user. Placement of *new* tabs (`pi.sessions.tab_order.place`)
--- is automatic; this reconciles a tabline that already drifted.
---@return integer moved
function M.sync_tabs()
    local moved = TabOrder.reconcile()
    local Notify = require("pi.notify")
    if moved == 0 then
        Notify.info("Tabline already follows the session list")
    else
        Notify.info(("Moved %d tab(s) into list order"):format(moved))
    end
    M.request_refresh()
    return moved
end

--- Toggle fold/unfold for the session under cursor.
--- On a parent row with children: toggles fold state for that parent.
--- On a child row: collapses that child's parent and moves cursor to the parent row.
local function toggle_fold_under_cursor()
    local cur_win = vim.api.nvim_get_current_win()
    local cursor = vim.api.nvim_win_get_cursor(cur_win)
    local lnum = cursor[1]
    local row = rows[lnum]
    if not row then
        return
    end

    if row.is_group then
        -- Worktree group header: fold its session rows; keep the cursor on it.
        local key = row_fold_key(row)
        if key then
            parent_folds[key] = not (row.collapsed == true)
            M._render()
            for new_lnum, r in ipairs(rows) do
                if r.is_group and r.group_id == row.group_id then
                    pcall(vim.api.nvim_win_set_cursor, cur_win, { new_lnum, 0 })
                    break
                end
            end
        end
        return
    end

    if row.depth and row.depth > 0 then
        local parent_row = nil
        local parent_lnum = nil
        for p = lnum - 1, 1, -1 do
            if rows[p] and not rows[p].is_group and (rows[p].depth == nil or rows[p].depth == 0) then
                parent_row = rows[p]
                parent_lnum = p
                break
            end
        end
        if not parent_row then
            return
        end
        local parent_sess = parent_row.session
        if not parent_sess and parent_row.session_id then
            local Sessions = require("pi.sessions.manager")
            parent_sess = Sessions.get_by_id(parent_row.session_id)
        end
        local key = row_fold_key(parent_row)
        if key then
            parent_folds[key] = true
            M._render()
            local target_lnum = parent_lnum
            for new_lnum, r in ipairs(rows) do
                if
                    (r.session_id and r.session_id == parent_row.session_id)
                    or (parent_sess and r.session == parent_sess)
                then
                    target_lnum = new_lnum
                    break
                end
            end
            pcall(vim.api.nvim_win_set_cursor, cur_win, { target_lnum, 0 })
        end
        return
    end

    if row.has_children then
        local parent_sess = row.session
        if not parent_sess and row.session_id then
            local Sessions = require("pi.sessions.manager")
            parent_sess = Sessions.get_by_id(row.session_id)
        end
        local key = row_fold_key(row)
        if key then
            local current = row.collapsed == true
            parent_folds[key] = not current
            M._render()
        end
    end
end

--- Toggle hidden sub-session rows for the row under the cursor's parent
--- lineage: on a parent row toggles that parent's hidden children; on a child
--- row toggles its parent's (the subagent's own rows live under the parent).
--- `H` remains the global switch across all sessions.
local function toggle_hidden_under_cursor()
    local lnum = vim.api.nvim_win_get_cursor(0)[1]
    local row = rows[lnum]
    if not row then
        return
    end

    local parent_sess = nil
    if is_child_row(row) then
        for p = lnum - 1, 1, -1 do
            if rows[p] and (rows[p].depth == nil or rows[p].depth == 0) then
                parent_sess = rows[p].session
                if not parent_sess and rows[p].session_id then
                    local Sessions = require("pi.sessions.manager")
                    parent_sess = Sessions.get_by_id(rows[p].session_id)
                end
                break
            end
        end
        if not parent_sess then
            return
        end
    else
        parent_sess = row.session
        if not parent_sess and row.session_id then
            local Sessions = require("pi.sessions.manager")
            parent_sess = Sessions.get_by_id(row.session_id)
        end
    end
    if not parent_sess then
        return
    end
    M.toggle_show_hidden_children(parent_sess)
    M._render()
end

--- Collapse all parent sessions with children.
local function collapse_all_folds()
    local Sessions = require("pi.sessions.manager")
    local cur_win = vim.api.nvim_get_current_win()
    local cur_row = rows[vim.api.nvim_win_get_cursor(cur_win)[1]]
    local parent_to_target = nil
    if cur_row and cur_row.depth and cur_row.depth > 0 then
        for p = vim.api.nvim_win_get_cursor(cur_win)[1] - 1, 1, -1 do
            if rows[p] and not rows[p].is_group and (rows[p].depth == nil or rows[p].depth == 0) then
                parent_to_target = rows[p].session_id
                break
            end
        end
    end

    for _, r in ipairs(rows) do
        if r.has_children then
            local key = row_fold_key(r)
            if key then
                parent_folds[key] = true
            end
        end
    end

    for _, session in ipairs(Sessions.list()) do
        local root_id = session.view_parent_id or session.id
        local parent_sess = session.view_parent_id and Sessions.get_by_id(root_id) or session
        if parent_sess then
            local visible = get_visible_children(parent_sess, session.view_parent_id and session.id or nil)
            if #visible > 0 then
                local key = parent_key(parent_sess) or root_id
                if key then
                    parent_folds[key] = true
                end
            end
        end
    end

    M._render()

    if parent_to_target then
        for new_lnum, r in ipairs(rows) do
            if r.session_id == parent_to_target and (r.depth == nil or r.depth == 0) then
                pcall(vim.api.nvim_win_set_cursor, cur_win, { new_lnum, 0 })
                break
            end
        end
    end
end

--- Expand all parent sessions with children.
local function expand_all_folds()
    local Sessions = require("pi.sessions.manager")
    for k in pairs(parent_folds) do
        parent_folds[k] = false
    end
    for _, r in ipairs(rows) do
        if r.has_children then
            local key = row_fold_key(r)
            if key then
                parent_folds[key] = false
            end
        end
    end
    for _, session in ipairs(Sessions.list()) do
        local root_id = session.view_parent_id or session.id
        local parent_sess = session.view_parent_id and Sessions.get_by_id(root_id) or session
        if parent_sess then
            local key = parent_key(parent_sess) or root_id
            if key then
                parent_folds[key] = false
            end
        end
    end
    M._render()
end

---@return integer
local function ensure_buf()
    if buf and vim.api.nvim_buf_is_valid(buf) then
        return buf
    end
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, "pi://sessions")
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].buflisted = false
    vim.bo[buf].filetype = Ft.sessions
    vim.bo[buf].modifiable = false

    local map_opts = { buffer = buf, nowait = true }
    vim.keymap.set("n", "<CR>", function()
        jump_under_cursor()
    end, vim.tbl_extend("force", map_opts, { desc = "Open this session" }))
    vim.keymap.set("n", "o", open_under_cursor, vim.tbl_extend("force", map_opts, { desc = "Open this session" }))
    vim.keymap.set("n", "a", function()
        jump_under_cursor(true)
    end, vim.tbl_extend("force", map_opts, { desc = "Open this session and append to its prompt" }))
    vim.keymap.set("n", "i", function()
        jump_under_cursor(true)
    end, vim.tbl_extend("force", map_opts, { desc = "Open this session and append to its prompt" }))
    vim.keymap.set("n", "r", rename_under_cursor, vim.tbl_extend("force", map_opts, { desc = "Rename this session" }))
    vim.keymap.set(
        "n",
        "s",
        stats_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Show this session's stats" })
    )
    vim.keymap.set("n", "c", compact_under_cursor, vim.tbl_extend("force", map_opts, { desc = "Compact this session" }))
    vim.keymap.set(
        "n",
        "d",
        diff_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Review this session's diff" })
    )
    vim.keymap.set("n", "f", fork_under_cursor, vim.tbl_extend("force", map_opts, { desc = "Fork this session" }))
    vim.keymap.set("n", "C", clone_under_cursor, vim.tbl_extend("force", map_opts, { desc = "Clone this session" }))
    vim.keymap.set(
        "n",
        "t",
        tree_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Navigate this session's tree" })
    )
    vim.keymap.set(
        "n",
        "p",
        preview_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Preview session (read-only viewer)" })
    )
    vim.keymap.set(
        "n",
        "x",
        close_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Close sub-session, session tab, or worktree group" })
    )
    vim.keymap.set(
        "n",
        "n",
        new_session_in_checkout_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "New session in this checkout (new tab)" })
    )
    vim.keymap.set(
        "n",
        "N",
        new_worktree_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "New worktree or main checkout (new tab)" })
    )
    vim.keymap.set(
        "n",
        "<Tab>",
        toggle_fold_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Fold / unfold sub-sessions" })
    )
    vim.keymap.set(
        "n",
        "za",
        toggle_fold_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Fold / unfold sub-sessions" })
    )
    vim.keymap.set(
        "n",
        "zM",
        collapse_all_folds,
        vim.tbl_extend("force", map_opts, { desc = "Collapse all sub-sessions" })
    )
    vim.keymap.set("n", "zR", expand_all_folds, vim.tbl_extend("force", map_opts, { desc = "Expand all sub-sessions" }))
    vim.keymap.set("n", "H", function()
        M.toggle_show_hidden_children()
        M._render()
    end, vim.tbl_extend("force", map_opts, { desc = "Toggle hidden sub-sessions" }))
    vim.keymap.set(
        "n",
        "h",
        toggle_hidden_under_cursor,
        vim.tbl_extend("force", map_opts, { desc = "Toggle hidden sub-sessions of this session" })
    )
    vim.keymap.set("n", "R", function()
        name_cache = setmetatable({}, { __mode = "k" })
        -- A repository can appear (git init / worktree add) while the list is
        -- open; R re-detects the worktrees along with the names.
        TabOrder.reset()
        M._render()
    end, vim.tbl_extend("force", map_opts, { desc = "Refresh session list" }))
    vim.keymap.set("n", "S", function()
        M.sync_tabs()
    end, vim.tbl_extend("force", map_opts, { desc = "Sync the tabline to this list's order" }))
    vim.keymap.set("n", "q", function()
        M.close()
    end, vim.tbl_extend("force", map_opts, { desc = "Close session list" }))
    vim.keymap.set("n", "?", function()
        toggle_help(vim.api.nvim_get_current_win())
    end, vim.tbl_extend("force", map_opts, { desc = "Toggle help" }))

    return buf
end

--- Resolve a dimension (columns/lines) from a config value; values < 1 are
--- fractions of the available space.
---@param value number
---@param available integer
---@return integer
local function resolve_dimension(value, available)
    if value < 1 then
        return math.max(1, math.floor(available * value))
    end
    return math.max(1, math.floor(value))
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

---@param b integer
---@return integer?
local function open_side_win(b)
    local cfg = Config.options.sessions_list
    local position = cfg.position or "left"
    local tab = current_tab()
    local column = Workspace.column_for(tab, position)
    if column then
        -- The workspace owns frame placement: it creates the side column at
        -- the tab's edge (or joins one that already exists), pins the width to
        -- the session list's config and keeps the chat column inboard of it.
        return Workspace.claim_panel(tab, "sessions", b, {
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
    -- Legacy horizontal rows (top/bottom) are not part of the three-column
    -- workspace: they keep the historical split and registry claim.
    local cmd = position == "top" and ("topleft " .. cfg.height .. "split") or ("botright " .. cfg.height .. "split")
    vim.cmd(cmd)
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, b)
    set_list_win_opts(win)
    vim.wo[win].winfixheight = true
    -- Register with the sidebar stacking coordinator so shared edges are
    -- divided between panels instead of competing (restack runs on claim).
    require("pi.ui.sidebar").claim(tab, position, "sessions", win, { weight = 1, order = cfg.order })
    return win
end

---@param b integer
---@return integer
local function open_float_win(b)
    local cfg = Config.options.sessions_list.float
    local width = resolve_dimension(cfg.width, vim.o.columns)
    local height = resolve_dimension(cfg.height, vim.o.lines - vim.o.cmdheight - 1)
    local col = math.floor((vim.o.columns - width) / 2)
    local row = math.floor((vim.o.lines - vim.o.cmdheight - 1 - height) / 2)
    local win = vim.api.nvim_open_win(b, true, {
        relative = "editor",
        width = width,
        height = height,
        col = col,
        row = math.max(0, row),
        style = "minimal",
        border = cfg.border or "rounded",
        title = " sessions ",
        title_pos = "center",
    })
    set_list_win_opts(win)
    vim.wo[win].winhighlight = Highlights.SESSIONS_LIST_WINHIGHLIGHT
    return win
end

--- Layout mode for the list window. `sessions_list.mode` wins when set to
--- "side"/"float"; "follow" (default) matches the current tab's chat layout,
--- falling back to the configured default layout mode.
---@return pi.LayoutMode
local function resolve_mode()
    local mode = Config.options.sessions_list.mode or "follow"
    if mode == "side" then
        return "side"
    end
    if mode == "float" then
        return "float"
    end
    local Sessions = require("pi.sessions.manager")
    local session = Sessions.get()
    -- A session without a bound chat (shim/fake sessions in tests, sessions
    -- mid-attach) has no layout to follow; fall back to the default.
    if session and session.chat then
        return session.chat:layout()
    end
    return Config.resolve_default_layout_mode()
end

---@param tab pi.TabId
---@return integer?
local function win_for(tab)
    local win = wins[tab]
    if win and vim.api.nvim_win_is_valid(win) then
        return win
    end
    if win then
        -- The list window died without M.close (external :q / Ctrl-W c, tab
        -- closed): the window is already gone, so drop its stacking claim.
        Workspace.release_panel(tab, "sessions")
    end
    wins[tab] = nil
    return nil
end

--- Public accessor: the sessions-list window open in `tab` (nil when none).
---@param tab pi.TabId
---@return integer?
function M.win(tab)
    return win_for(tab)
end

--- Open (or focus) the sessions list in the current tab.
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
end

--- Close the sessions list window in the current tab (no-op when absent).
--- Close `tab`'s session-list window (no-op when absent). Safe for a tab the
--- user is not looking at: releasing a panel claim and closing a window never
--- change the current tabpage.
---@param tab pi.TabId
function M.close_tab(tab)
    wins[tab] = nil
    -- Window first, then the claim release + geometry pass (both inside the
    -- workspace, so the remaining panels and the chat column re-expand).
    Workspace.release_panel(tab, "sessions")
end

function M.close()
    show_hidden_children = false
    parent_hidden = {}
    M.close_tab(current_tab())
end

--- True when the current window is a `:PiSessions` list.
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
    return vim.bo[b].filetype == Ft.sessions
end

--- Toggle the sessions list in the current tab.
function M.toggle()
    if win_for(current_tab()) then
        M.close()
    else
        M.open()
    end
end

--- Test hook: set the blink animation tick (drives dot/marker blink phase).
---@param tick integer
function M._set_blink_tick(tick)
    blink_tick = tick
end

--- Test hook: set the spinner animation tick (drives the auto-title frames).
---@param tick integer
function M._set_spinner_tick(tick)
    spinner_tick = tick
end

--- Test hook: resolved display name for a session (nil while fetching).
---@param session pi.Session
---@return string?
function M._name_of(session)
    return resolve_name(session)
end

--- Test hook: trigger a name fetch for a session (initial fetch, or retry of
--- an entry that resolved empty).
---@param session pi.Session
function M._fetch_name(session)
    fetch_name(session)
end

--- Test hook: whether a parent session's sub-sessions are collapsed.
---@param parent_sess pi.Session|string?
---@param is_active_parent? boolean
---@return boolean
function M._is_parent_collapsed(parent_sess, is_active_parent)
    return is_parent_collapsed(parent_sess, is_active_parent)
end

--- Test hook: toggle collapsed state for a parent session.
---@param parent_sess pi.Session|string?
---@param is_active_parent? boolean
---@return boolean?
function M._toggle_parent_collapsed(parent_sess, is_active_parent)
    return toggle_parent_collapsed(parent_sess, is_active_parent)
end

--- Test hook: reset all fold state.
function M._reset_folds()
    parent_folds = {}
end

--- Test hook: drop all module state.
function M._reset()
    stop_blink()
    stop_spinner()
    blink_tick = 0
    spinner_tick = 0
    for list_win in pairs(help_wins) do
        close_help(list_win)
    end
    if buf and vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    buf = nil
    wins = {}
    rows = {}
    name_cache = setmetatable({}, { __mode = "k" })
    refresh_scheduled = false
    child_completion_seen = {}
    parent_folds = {}
    parent_hidden = {}
    TabOrder.reset()
end

return M
