--- Todo panel (:PiTodo) — persistent sidebar view of the viewed session's todo
--- list.
---
--- The state is a read-only mirror of the agent's `todo_write` tool results:
--- sessions/manager.lua routes every tool_execution_end (live and replay) with
--- a todo tool through update_from_details(), which stores the latest
--- { todos, completed, total } snapshot and re-renders any open panel window.
---
--- The mirror is keyed per SESSION object, and a tab's panel always renders
--- the session that tab is currently VIEWING (sessions/manager.lua binds one
--- session per tab at a time; viewing a subagent child rebinds the tab, and
--- switching back to the parent rebinds the parent). Keying by session object
--- — not by session id, which mutates (`tmp-N` → backend id via
--- `migrate_session_id`), and not per tab, since a tab hosts several sessions
--- over time — is what keeps a child's todos from overwriting or mixing into
--- its parent's list. A detached session's writes are stored silently: they
--- never steal the panel or auto-open it. Auto-open on the empty→non-empty
--- transition fires only when the WRITING session is the viewed session of
--- its tab, and it is per-tab: a panel window can only be created in the
--- CURRENT tab (a split in another tabpage would steal focus), so when the
--- event arrives while that tab is in the background the pending marker stays
--- set and the TabEnter autocmd below opens the panel as soon as the user
--- enters that tab — consuming the marker only if the tab's then-viewed
--- session still has todos (re-resolved at consumption time).
---
--- Window layout mirrors pi.ui.sessions: one window per tab in `wins[tab]`.
--- Unlike the sessions list (whose rows are global, so one shared buffer
--- serves every window), todo state is per-tab: each tab gets its own scratch
--- buffer in `bufs[tab]`, and a refresh writes only that tab's buffer.
--- Edge sharing is delegated to pi.ui.sidebar (the stacking coordinator):
--- opening claims the tab's sidebar edge with key "todo" and a weight/order
--- derived from todo.panel.height / todo.panel.position; every close path
--- closes the window first, then releases the claim (release is idempotent).
--- When other panels already hold the edge, the panel splits the last
--- registered window, landing in the shared column/row ("above" tops the
--- stack and claims registry order 0.5; "below" appends after the sessions
--- panel); otherwise it opens as its own vertical-split column sized after
--- the sessions-list config. Geometry is owned by sidebar.restack on every
--- claim/release: todo.panel.height < 1 is the claim weight itself (default
--- 0.5), >= 1 (absolute lines) is normalized against the column budget
--- (lines - cmdheight - 2). Standalone columns are winfixwidth, so the
--- column width survives layout churn.

local M = {}

local Config = require("pi.config")
local Ft = require("pi.filetypes")
local PanelHeader = require("pi.ui.panel_header")
local Sidebar = require("pi.ui.sidebar")
local Workspace = require("pi.ui.workspace")

--- Buffer-local namespace of the panel's header/row highlights.
local ns = vim.api.nvim_create_namespace("pi-todo-panel")

--- The panel's header shell (pi.ui.panel_header): 2-space indent, icon, name
--- and the progress fraction — the same container as :PiTasks and
--- :PiCompactions. Only the metric changes per render.
---@type pi.PanelSpec
local TITLE_SPEC = {
    name = "Todo",
    noun = "todos",
    -- nf-md-format-list-checks (the todo_write tool icon), by codepoint so the
    -- PUA glyph never gets lost in edits
    icon = vim.fn.nr2char(0xF0756, 1),
}

---@class pi.TodoItem
---@field content string
---@field status "pending"|"in_progress"|"completed"
---@field activeForm? string

---@class pi.TodoDetails
---@field todos pi.TodoItem[]
---@field completed integer
---@field total integer

--- Panel configuration with the documented defaults applied inline.
--- Config.options.todo is owned by another change (G19); everything here is
--- defensive so the panel works even before the key lands in config.lua.
---@class pi.TodoPanelResolvedConfig
---@field auto_open boolean
---@field height number
---@field position "left"|"right"|"above"|"below"
---@field width number
---@field order? number stacking order inside the shared side column (todo.panel.order)
---@field hide_when_empty boolean

--- How the panel window in a tab came to be open.
---   manual: the user ran :PiTodo (M.open()/M.toggle()) — the panel stays open
---           and shows its composed empty state when the list empties (unless
---           hide_when_empty = false, same behavior).
---   auto:   opened by the empty→non-empty transition when
---           todo.panel.auto_open is set — when the list clears and
---           hide_when_empty is true, the panel closes instead of lingering.
---@alias pi.TodoOpenedBy "auto"|"manual"

--- Latest todo snapshot per SESSION (a tab can host several sessions over
--- time — parent + subagent children — and each keeps its own list; a tab's
--- panel renders whichever of them the tab is currently viewing).
---@type table<pi.Session, pi.TodoDetails>
local state = {}

--- Newest NON-EMPTY snapshot per session, kept when the list gets cleared so
--- the empty state can report what the list held (`5/5 completed`) instead of
--- only saying that it is gone. Never read while the list is non-empty.
---@type table<pi.Session, pi.TodoDetails>
local last_filled = {}

---@type table<pi.TabId, integer> panel window per tab
local wins = {}

---@type table<pi.TabId, integer> panel scratch buffer per tab (todo state is
--- per-tab, so two tabs with the panel open must not share one buffer)
local bufs = {}

--- How each open panel was opened (see pi.TodoOpenedBy).
---@type table<pi.TabId, pi.TodoOpenedBy>
local opened_by = {}

--- Non-nil while a scheduled refresh is pending.
local refresh_scheduled = false

--- Set per tab when an empty→non-empty transition should auto-open that tab's
--- panel. Consumed by the scheduled refresh when the tab is also the current
--- tab, or by the TabEnter autocmd below once the user enters the tab.
---@type table<pi.TabId, boolean>
local auto_open_pending = {}

---@return pi.TabId
local function current_tab()
    return vim.api.nvim_get_current_tabpage()
end

--- Normalize `todo.panel.position` to one of the supported placements.
---@param value any
---@return "left"|"right"|"above"|"below"
local function normalize_position(value)
    if value == "left" or value == "right" or value == "above" or value == "below" then
        return value
    end
    return "right"
end

--- Read the panel config with the documented defaults applied defensively.
---@return pi.TodoPanelResolvedConfig
local function panel_config()
    local todo_cfg = Config.options.todo or {}
    local panel = todo_cfg.panel or {}
    return {
        auto_open = panel.auto_open == true,
        height = (type(panel.height) == "number" and panel.height > 0) and panel.height or 0.5,
        position = normalize_position(panel.position),
        width = (type(panel.width) == "number" and panel.width > 0) and panel.width or 40,
        order = type(panel.order) == "number" and panel.order or nil,
        hide_when_empty = panel.hide_when_empty ~= false,
    }
end

--- Whether `details` describes a non-empty todo list.
---@param details pi.TodoDetails?
---@return boolean
local function has_todos(details)
    return details ~= nil and details.total ~= nil and details.total > 0 and type(details.todos) == "table"
end

--- Resolve the session whose state a tab's panel renders: the session the
--- manager currently has bound to that tab (its VIEWED session). Lazy require
--- keeps the manager out of the todo module's load path (the manager itself
--- requires pi.todo lazily). Nil when the tab hosts no session.
---@param tab pi.TabId
---@return pi.Session?
local function viewed_session(tab)
    local ok, Manager = pcall(require, "pi.sessions.manager")
    if ok and type(Manager) == "table" and type(Manager.get_for_tab) == "function" then
        return Manager.get_for_tab(tab)
    end
    return nil
end

--- The todo snapshot of `tab`'s viewed session (nil when the tab hosts no
--- session, or that session never wrote todos).
---@param tab pi.TabId
---@return pi.TodoDetails?
local function state_for_tab(tab)
    local session = viewed_session(tab)
    return session ~= nil and state[session] or nil
end

--- The hint every todo empty state ends with: `q` is the panel's only key.
local EMPTY_HINT = "q close"

--- Copy of the composed empty state (pi.PanelEmpty), per reason and language.
---
--- The todo panel already localizes its rows (`pi.todo.tool_ui.resolve_lang`),
--- so its empty state follows the same language; `cleared` carries only the
--- headline because its detail is the last non-empty progress fraction, which
--- is already localized by `progress_text`.
---@type table<"en"|"zh", { no_session: pi.PanelEmpty, never: pi.PanelEmpty, cleared: string }>
local EMPTY_TEXT = {
    en = {
        cleared = "the list was cleared",
        no_session = { headline = "no session in this tab", detail = "open one from :PiSessions" },
        never = { headline = "nothing planned yet", detail = "ask, and I'll track it" },
    },
    zh = {
        cleared = "清单已经清空了",
        no_session = { headline = "此标签还没有会话", detail = "从 :PiSessions 里挑一个" },
        never = { headline = "还没有任务清单", detail = "说要做什么，我拆给你看" },
    },
}

--- Language of the empty state: the same resolution the checklist rows use.
--- pcall'd because the panel must keep working while pi.todo.tool_ui is absent
--- or stubbed (the specs replace it wholesale).
---@return "en"|"zh"
local function empty_lang()
    local ok, lang = pcall(function()
        return require("pi.todo.tool_ui").resolve_lang()
    end)
    if ok and lang == "zh" then
        return "zh"
    end
    return "en"
end

--- Why this tab's panel has nothing to list, and what it should say about it.
---
--- The three reasons are already known here and each has a different next move
--- for the user, so the panel reports the reason instead of a bare `no todos`
--- (see doc/usage.md#the-pitodo-panel):
---   - no session in the tab    -> where to get one
---   - the session never wrote  -> what will fill the list
---   - the list was cleared     -> what it held, from the last non-empty snapshot
---@param tab pi.TabId
---@return pi.PanelEmpty
local function empty_state(tab)
    local copy = EMPTY_TEXT[empty_lang()]
    local session = viewed_session(tab)
    if session == nil then
        return { headline = copy.no_session.headline, detail = copy.no_session.detail, hint = EMPTY_HINT }
    end
    if state[session] == nil then
        return { headline = copy.never.headline, detail = copy.never.detail, hint = EMPTY_HINT }
    end
    local filled = last_filled[session]
    local detail, detail_hl = nil, nil
    if filled ~= nil then
        local ok, progress = pcall(function()
            return require("pi.todo.tool_ui").progress_text(filled)
        end)
        if ok and type(progress) == "string" and progress ~= "" then
            detail = progress
        end
        -- A list that was finished before it was cleared gets the completion
        -- colour; a half-done one stays dim chrome.
        if filled.completed ~= nil and filled.completed == filled.total then
            detail_hl = "PiTodoDone"
        end
    end
    return { headline = copy.cleared, detail = detail, detail_hl = detail_hl, hint = EMPTY_HINT }
end

--- The panel's display width in cells: the open window's width when there is
--- one, else the configured `todo.panel.width` resolved against the editor
--- width (a value < 1 is a fraction). The panel paints once before its window
--- exists (open() needs the lines to decide whether to open at all) and open()
--- re-renders once the window is up, so the centring converges on the real
--- width.
---@param tab pi.TabId
---@return integer
local function panel_width(tab)
    local win = wins[tab]
    if win and vim.api.nvim_win_is_valid(win) then
        local ok, width = pcall(vim.api.nvim_win_get_width, win)
        if ok and type(width) == "number" and width > 0 then
            return width
        end
    end
    local spec = panel_config().width
    if spec < 1 then
        return math.max(1, math.floor(vim.o.columns * spec))
    end
    return math.max(1, math.floor(spec))
end

--- Render lines for the panel's content, with the shared panel shell applied
--- (lua/pi/ui/panel_header.lua — spacer, title, spacer, then rows or the empty
--- state). The title carries the panel-specific metric: the progress fraction
--- from pi.todo.tool_ui. The returned chunk map holds the extmark highlights
--- for the header block (PiPanelTitle) and the empty state's detail line, and
--- nothing for the checklist rows — those stay plain.
--- Returns nil when the panel should render nothing. An empty list renders the
--- title plus the composed empty state (empty_state above) only for
--- manually-opened panels (or when hide_when_empty is false); auto-opened
--- panels are closed by refresh() instead.
---@param tab pi.TabId
---@return string[]? lines
---@return table<integer, [integer, integer, string][]>? chunks
local function panel_lines(tab)
    local details = state_for_tab(tab)
    local cfg = panel_config()
    -- The explicit nil check doubles as LuaLS's narrowing (a helper function
    -- like has_todos is not treated as a type guard).
    if details == nil or not has_todos(details) then
        if cfg.hide_when_empty and opened_by[tab] ~= "manual" then
            return nil
        end
        local header = PanelHeader.build(vim.tbl_extend("force", TITLE_SPEC, {
            empty = empty_state(tab),
            width = panel_width(tab),
        }))
        return header.lines, header.chunks
    end
    local todos = details.todos
    local completed = details.completed or 0
    local total = details.total or #todos
    -- pi.todo.tool_ui is developed in a separate change; degrade gracefully
    -- (plain list) instead of erroring while it is absent or broken.
    local lines
    local ok, result = pcall(function()
        return require("pi.todo.tool_ui").format_lines(details)
    end)
    if ok and type(result) == "table" then
        lines = result
    else
        lines = {}
        lines[#lines + 1] = tostring(completed) .. "/" .. tostring(total)
        for _, t in ipairs(todos) do
            lines[#lines + 1] = t.content
        end
    end
    -- format_lines leads with its own progress header; the panel replaces it
    -- with the shell's `Todo · <progress>` title line and keeps the rows.
    local progress = tostring(completed) .. "/" .. tostring(total)
    local p_ok, text = pcall(function()
        return require("pi.todo.tool_ui").progress_text(details)
    end)
    if p_ok and type(text) == "string" and text ~= "" then
        progress = text
    end
    ---@type pi.PanelRow[]
    local rows = {}
    for i = 2, #lines do
        rows[#rows + 1] = { line = tostring(lines[i]) }
    end
    local header = PanelHeader.build(vim.tbl_extend("force", TITLE_SPEC, { metric = progress }), rows)
    return header.lines, header.chunks
end

--- Rebuild `tab`'s panel buffer contents from `tab`'s viewed session's state
--- (no-op when there is nothing to show).
---@param tab pi.TabId
---@return boolean true when lines were written
local function render_buf(tab)
    local b = bufs[tab]
    if not b or not vim.api.nvim_buf_is_valid(b) then
        return false
    end
    local lines, chunks = panel_lines(tab)
    if not lines then
        return false
    end
    vim.bo[b].modifiable = true
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].modifiable = false
    vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
    for lnum, line_chunks in pairs(chunks or {}) do
        for _, chunk in ipairs(line_chunks) do
            pcall(vim.api.nvim_buf_set_extmark, b, ns, lnum - 1, chunk[1], {
                end_col = chunk[2],
                hl_group = chunk[3],
                priority = 10,
            })
        end
    end
    return true
end

--- Buffer-local options for the tab's scratch panel buffer.
---@param b integer
---@param tab pi.TabId
local function setup_buf(b, tab)
    -- Buffer names must be unique; the per-tab suffix keeps several open
    -- panels distinguishable in :ls.
    vim.api.nvim_buf_set_name(b, ("pi://todo-%d"):format(tab))
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "hide"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = Ft.todo
    vim.bo[b].modifiable = false
    vim.keymap.set("n", "q", function()
        M.close()
    end, { buffer = b, nowait = true, desc = "Close todo panel" })
end

---@param tab pi.TabId
---@return integer
local function ensure_buf(tab)
    local b = bufs[tab]
    if b and vim.api.nvim_buf_is_valid(b) then
        return b
    end
    b = vim.api.nvim_create_buf(false, true)
    bufs[tab] = b
    setup_buf(b, tab)
    return b
end

--- Window-local options for the panel window.
---@param win integer
---@param stacked boolean true when the panel is a split inside the sessions column
local function set_win_opts(win, stacked)
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].foldenable = false
    vim.wo[win].list = false
    vim.wo[win].spell = false
    vim.wo[win].cursorline = false
    vim.wo[win].winfixbuf = true
    if stacked then
        vim.wo[win].winfixheight = true
        vim.wo[win].winfixwidth = true
    else
        vim.wo[win].winfixwidth = true
    end
end

--- The side column the panel opens at: `todo.panel.position = "left"|"right"`
--- names it directly; the legacy "above"/"below" keeps following the
--- sessions list's edge and stacks around that panel instead.
---@param tab pi.TabId
---@return pi.SidebarEdge
local function panel_edge(tab)
    local position = panel_config().position
    if position == "left" then
        return "left"
    end
    if position == "right" then
        return "right"
    end
    local sl = Config.options.sessions_list or {}
    return Sidebar.effective_edge(tab, sl.position)
end

--- Claim options for pi.ui.sidebar derived from the panel config.
--- Weight: the configured share is mapped against the neighbouring panels'
--- weight 1 — `height < 1` (column-share fraction f) becomes weight
--- f/(1-f) (f = 0.5 → weight 1, the even split); `height >= 1` (absolute
--- lines L) becomes weight L/(budget-L) with the column budget
--- (lines - cmdheight - 2), so restack approximates the pinned share.
--- Order: `todo.panel.order` names the slot explicitly. The legacy "above"
--- position really means "before the sessions panel" (order 1), so it clamps
--- the configured order to the 0.5 slot it has always used; every other
--- position leaves the configured order (or the sidebar ORDER map) alone.
---@param cfg pi.TodoPanelResolvedConfig
---@return { weight: number, order?: number }
local function claim_opts(cfg)
    local weight
    if cfg.height < 1 then
        weight = cfg.height / math.max(0.01, 1 - cfg.height)
    else
        local budget = math.max(1, vim.o.lines - vim.o.cmdheight - 2)
        weight = cfg.height / math.max(1, budget - cfg.height)
    end
    local opts = { weight = weight }
    if cfg.position == "above" then
        opts.order = math.min(cfg.order or 0.5, 0.5)
    else
        opts.order = cfg.order
    end
    return opts
end

--- Open the panel stacked with the panels already registered on `edge`:
--- focus the last of them and split it (horizontal split for left/right
--- edges, vertical for top/bottom), so the new window shares that
--- column/row. `panel.position` picks the side of the anchor the window
--- lands on. Geometry is sidebar's: the claim that follows restacks the
--- edge to the configured weights, so no height is computed here.
---@param edge pi.SidebarEdge
---@param anchor integer window of the last panel registered on `edge`
---@param b integer
---@return integer?
local function open_stacked(edge, anchor, b)
    local ok, err = pcall(vim.api.nvim_set_current_win, anchor)
    if not ok then
        require("pi.notify").warn("Cannot open todo panel: " .. tostring(err))
        return nil
    end
    local cfg = panel_config()
    local vertical = edge == "left" or edge == "right"
    local cmd = (cfg.position == "above" and "leftabove " or "rightbelow ") .. (vertical and "split" or "vsplit")
    vim.cmd(cmd)
    local win = vim.api.nvim_get_current_win()
    pcall(vim.api.nvim_win_set_buf, win, b)
    set_win_opts(win, true)
    return win
end

--- Open the panel as its own sidebar column, sized after the sessions-list
--- config (position left → topleft vsplit, right → botright vsplit).
--- Falls back to the documented defaults when sessions_list is absent.
---@param tab pi.TabId
---@param b integer
---@return integer?
local function open_standalone(tab, b)
    local sl = Config.options.sessions_list or {}
    local position = sl.position == "right" and "right" or "left"
    -- `sessions_list.width` is a column count when >= 1 and a fraction of the
    -- editor width when < 1 (the shipped default is 0.2).
    local width = (type(sl.width) == "number" and sl.width > 0) and sl.width or 40
    if width < 1 then
        width = vim.o.columns * width
    end
    width = math.max(1, math.floor(width))
    local cmd = (position == "right" and "botright " or "topleft ") .. width .. "vsplit"
    vim.cmd(cmd)
    local win = vim.api.nvim_get_current_win()
    pcall(vim.api.nvim_win_set_buf, win, b)
    set_win_opts(win, false)
    return win
end

--- Whether the panel window is open in the current tab.
---@return boolean
function M.is_open()
    return M.win(current_tab()) ~= nil
end

--- The valid panel window for `tab`, cleaning stale entries.
---@param tab pi.TabId
---@return integer?
function M.win(tab)
    local win = wins[tab]
    if win and vim.api.nvim_win_is_valid(win) then
        return win
    end
    wins[tab] = nil
    return nil
end

--- Open the todo panel in the current tab. When other panels already hold
--- the tab's sidebar edge, the panel splits the last of them and stacks in
--- the shared column/row; otherwise it opens as its own sidebar column. The
--- window claims the edge in pi.ui.sidebar with a weight/order derived from
--- todo.panel.height / todo.panel.position. The panel shows its composed empty
--- state even when the list is empty (manually-opened windows ignore
--- hide_when_empty).
--- `how` records how the panel came to be open ("auto" for the auto_open
--- transition, default "manual" for :PiTodo); see pi.TodoOpenedBy.
---@param how? pi.TodoOpenedBy
function M.open(how)
    local tab = current_tab()
    local existing = M.win(tab)
    if existing then
        pcall(vim.api.nvim_set_current_win, existing)
        return
    end
    opened_by[tab] = how == "auto" and "auto" or "manual"
    local b = ensure_buf(tab)
    render_buf(tab)
    local lines = panel_lines(tab)
    if not lines then
        -- Nothing to show (e.g. format_lines produced no lines): do not open
        -- an empty window; the marker stays for a subsequent refresh.
        opened_by[tab] = nil
        return
    end
    local cfg = panel_config()
    local edge = panel_edge(tab)
    local column = Workspace.column_for(tab, edge)
    local win
    if column then
        -- Left/right columns are owned by the workspace: it creates the
        -- column, stacks the panel at its ORDER position (below the tasks
        -- panel by default), and pins the width/height. The weight keeps the
        -- configured todo.panel.height share.
        local claim = claim_opts(cfg)
        win = Workspace.claim_panel(tab, "todo", b, {
            edge = column,
            width = cfg.width,
            weight = claim.weight,
            order = claim.order,
            configure = function(w)
                set_win_opts(w, true)
            end,
        })
    else
        -- Legacy horizontal rows (top/bottom): keep the historical split and
        -- registry claim; the three-column workspace does not cover rows.
        local panels = Sidebar.panels(tab, edge)
        if #panels > 0 then
            win = open_stacked(edge, panels[#panels].win, b)
        end
        if not win then
            win = open_standalone(tab, b)
            -- The standalone split is always a vertical column
            -- (topleft/botright vsplit), so the claim edge is the side it
            -- opened on even when the configured position named a row.
            edge = (Config.options.sessions_list or {}).position == "right" and "right" or "left"
        end
        if win then
            -- Claim after the buffer is set: restack pins the window geometry.
            Sidebar.claim(tab, edge, "todo", win, claim_opts(cfg))
        end
    end
    if win then
        wins[tab] = win
        -- Paint again now that the window exists: the empty state is centred on
        -- the window width, and the first paint only knew the configured one.
        render_buf(tab)
    end
end

--- Close `tab`'s panel window, if any, drop its opened_by marker, and
--- release the tab's column claim. The workspace does window-first-then-
--- release, and is harmless when the window already died behind our back.
---@param tab pi.TabId
local function close_for_tab(tab)
    wins[tab] = nil
    opened_by[tab] = nil
    Workspace.release_panel(tab, "todo")
end

--- Close `tab`'s panel window (no-op when absent). Safe for a tab the user is
--- not looking at.
---@param tab pi.TabId
function M.close_tab(tab)
    close_for_tab(tab)
end

--- Close the panel window in the current tab (no-op when absent).
function M.close()
    close_for_tab(current_tab())
end

--- Toggle the todo panel in the current tab (:PiTodo).
function M.toggle()
    if M.win(current_tab()) then
        M.close()
    else
        M.open()
    end
end

--- Re-render one open panel window under its tab's VIEWED session's state.
--- Auto-opened panels whose viewed session has no todos (and
--- hide_when_empty is on) close instead of showing an empty list;
--- manually-opened panels keep showing the placeholder. Window geometry is
--- not touched here: pi.ui.sidebar restacks the edge on every claim/release.
---@param tab pi.TabId
local function refresh_tab(tab)
    local cfg = panel_config()
    local cleared = not has_todos(state_for_tab(tab))
    if cleared and cfg.hide_when_empty and opened_by[tab] ~= "manual" then
        close_for_tab(tab)
        return
    end
    render_buf(tab)
end

--- Coalesced re-render of all open panel windows; each window renders the
--- state of the session its tab is currently VIEWING into its own buffer.
--- Auto-opened panels whose viewed session has no todos (and hide_when_empty
--- is on) are closed instead of showing an empty list. Called from
--- update_from_details (after vim.schedule), after open(), and from
--- on_session_closed().
function M.refresh()
    for tab, win in pairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            refresh_tab(tab)
        end
    end
end

--- The tab's viewed session changed (bind_chat rebind, tab detach): re-render
--- that tab's open panel under the NEW viewed session's state — closing it
--- when the new session has no todos (hide_when_empty, auto-opened panel) or
--- keeping the composed empty state for a manually-opened one. A closed
--- panel is not popped open here. Deferred via vim.schedule: safe from RPC
--- callbacks and session-switch flows.
---@param tab pi.TabId
function M.on_viewed_session_changed(tab)
    vim.schedule(function()
        if M.win(tab) then
            refresh_tab(tab)
        end
    end)
end

--- A session was removed (close_session/stop/process exit): drop its todo
--- state. Detached-but-alive sessions KEEP their state (a background child
--- may still be writing todos); only removed sessions are pruned. A refresh
--- is scheduled so any panel that was rendering the closed session converges.
---@param session pi.Session
function M.on_session_closed(session)
    if type(session) == "table" then
        state[session] = nil
        last_filled[session] = nil
    end
    if refresh_scheduled then
        return
    end
    refresh_scheduled = true
    vim.schedule(function()
        refresh_scheduled = false
        M.refresh()
    end)
end

--- The session object survived but its conversation was replaced (`new_session`,
--- or loading/resuming a different session file into the same tab session), so
--- the todo mirror must be dropped; detached-but-alive semantics of
--- on_session_closed do NOT apply here. The session's pending auto-open marker
--- is also cleared so a stale marker cannot pop a panel for the next
--- conversation. A refresh is scheduled using the same coalescing pattern as
--- on_session_closed so any panel rendering the replaced session converges
--- (auto-opened panels close under hide_when_empty, while manually opened
--- panels render the placeholder).
---@param session pi.Session
function M.on_conversation_replaced(session)
    if type(session) == "table" then
        state[session] = nil
        last_filled[session] = nil
        local tab = session.attached_tab or session.tab
        if tab then
            auto_open_pending[tab] = nil
        end
    end
    if refresh_scheduled then
        return
    end
    refresh_scheduled = true
    vim.schedule(function()
        refresh_scheduled = false
        M.refresh()
    end)
end

--- Update the mirror from parsed tool-result details and refresh/open panels.
--- Called from sessions/manager.lua on tool_execution_end (live and replay)
--- for todo tools, keyed to the ROUTING SESSION — including detached sessions,
--- whose state is stored silently and only surfaces when the session becomes
--- the viewed session of a tab. Safe to call from an RPC callback: UI work is
--- scheduled.
---
--- Transitions (per SESSION):
---   - non-empty details: store + refresh open panels; on the session's own
---     empty→non-empty transition with todo.panel.auto_open, mark the
---     session's attached tab's panel for auto-open — but only when the
---     writing session IS the viewed session of that tab (a detached child's
---     first todo write never pops a panel) — immediately when the tab is
---     also the current tab, otherwise deferred to the TabEnter autocmd (a
---     split window cannot be created in a non-current tabpage without
---     stealing focus). The marker is consumed only if the tab's then-viewed
---     session still has todos (re-resolved at consumption time).
---   - total == 0 (cleared): store the empty state. Auto-opened panels then
---     close on the next refresh (when hide_when_empty is true); panels the
---     user opened explicitly stay open and show a one-line "no todos"
---     placeholder instead of an empty list.
---@param details pi.TodoDetails
---@param session pi.Session the session the event belongs to; its own state
---   bucket is replaced (per-session keying), and auto-open keys off the tab
---   the session is attached to
function M.update_from_details(details, session)
    if type(details) ~= "table" or type(details.todos) ~= "table" then
        return
    end
    if type(session) ~= "table" then
        return
    end
    local tab = session.attached_tab or session.tab
    local is_viewed = tab ~= nil and viewed_session(tab) == session
    local was_empty = not has_todos(state[session])
    -- Remember the newest non-empty list before overwriting it: a cleared list
    -- still has something worth saying (`5/5 completed`).
    if has_todos(state[session]) then
        last_filled[session] = state[session]
    end
    state[session] = {
        todos = details.todos,
        completed = tonumber(details.completed) or 0,
        total = tonumber(details.total) or #details.todos,
    }
    if is_viewed and was_empty and has_todos(state[session]) and panel_config().auto_open then
        auto_open_pending[session.attached_tab] = true
    end
    if refresh_scheduled then
        return
    end
    refresh_scheduled = true
    vim.schedule(function()
        refresh_scheduled = false
        -- Consume an auto_open transition even though the details arrived from
        -- an RPC callback (update_from_details itself is a fast event). Only
        -- when the writing session's tab is also the current tab, though: a
        -- split window cannot be created in a non-current tabpage without
        -- stealing focus, so a background tab keeps its marker pending for the
        -- TabEnter autocmd. And re-resolve at consumption time: the writing
        -- session was viewed here when it wrote; if the tab's currently viewed
        -- session has no todos anymore (the view switched to another session,
        -- or the list cleared since), the panel must not open.
        if tab and auto_open_pending[tab] and tab == current_tab() then
            auto_open_pending[tab] = nil
            if not M.win(tab) and has_todos(state_for_tab(tab)) then
                M.open("auto")
            end
        end
        M.refresh()
    end)
end

--- The latest todo snapshot of the current tab's VIEWED session (nil when the
--- tab hosts no session, or that session never wrote todos).
---@return pi.TodoDetails?
function M.current()
    return state_for_tab(current_tab())
end

--- Return the todo snapshot for a specific session, regardless of which
--- tab (if any) it is bound to. Detached sessions are included.
---@param session pi.Session|nil
---@return pi.TodoDetails|nil
function M.get(session)
    return session ~= nil and state[session] or nil
end

--- Test hook: how the current tab's open panel came to be open.
---@return pi.TodoOpenedBy?
function M._opened_by()
    return opened_by[current_tab()]
end

--- Test hook: drop all module state, close every panel window, and release
--- its sidebar claims.
function M._reset()
    for tab, win in pairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_close, win, false)
        end
        Sidebar.release(tab, "todo")
    end
    for _, b in pairs(bufs) do
        if vim.api.nvim_buf_is_valid(b) then
            pcall(vim.api.nvim_buf_delete, b, { force = true })
        end
    end
    wins = {}
    bufs = {}
    state = {}
    last_filled = {}
    opened_by = {}
    refresh_scheduled = false
    auto_open_pending = {}
end

--- Autocmd group for the per-tab auto-open bookkeeping. Created at module
--- load; clear = true makes a re-require (tests drop package.loaded) replace
--- the previous group's autocmds instead of stacking duplicates.
local augroup = vim.api.nvim_create_augroup("pi-todo-panel", { clear = true })

--- Deferred auto-open: entering a tab consumes its pending auto_open marker.
--- The marker is only left pending when the event arrived while the tab was
--- in the background (the scheduled refresh cannot open a split there), so
--- the panel opens exactly here, with the tab as the current one — but only
--- if the tab's then-viewed session still has todos: the marker was left by
--- a session that WAS viewed here when it wrote, and the view may have
--- switched to another session (or the list cleared) since.
vim.api.nvim_create_autocmd("TabEnter", {
    group = augroup,
    callback = function()
        local tab = current_tab()
        if not auto_open_pending[tab] then
            return
        end
        auto_open_pending[tab] = nil
        if M.win(tab) or not panel_config().auto_open then
            return
        end
        if has_todos(state_for_tab(tab)) then
            M.open("auto")
        end
    end,
})

--- TabClosed reports the closed tab's NUMBER, not its handle (the key used
--- here), so prune pending markers whose handle is no longer alive. Only the
--- pending markers are cleaned up here — full per-tab state cleanup is not.
vim.api.nvim_create_autocmd("TabClosed", {
    group = augroup,
    callback = function()
        local alive = {}
        for _, t in ipairs(vim.api.nvim_list_tabpages()) do
            alive[t] = true
        end
        for t in pairs(auto_open_pending) do
            if not alive[t] then
                auto_open_pending[t] = nil
            end
        end
    end,
})

return M
