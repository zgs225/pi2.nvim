--- Pending attention state for blocking extension UI requests.
--- Raw pending entries are owned by sessions; this module provides the
--- cross-session API, aggregation, timer pruning, and redraw hooks.

local M = {}

local Dialog = require("pi.ui.dialog")
local Diff = require("pi.ui.diff")
local Notify = require("pi.notify")

---@alias pi.AttentionKind "diff"|"select"|"confirm"|"input"|"editor"|"ask"

---@class pi.AttentionEntry
---@field id string
---@field seq integer Global arrival order across sessions
---@field kind pi.AttentionKind
---@field expires_at integer?
---@field draft pi.AskAnswer[]? Answers a minimized `ask` float handed back, restored when it reopens
---@field open fun(): boolean opened
---@field hidden boolean? Set when the user dismissed the request without answering
--- it: it stays in the queue (the backend is still blocked) but no longer pops
--- back up on prompt focus — only an explicit :PiAttention opens it again.

---@class pi.AttentionTabState
---@field count integer
---@field hidden integer Requests the user minimized (`hidden`) — kept in the queue, but not
--- auto-reopened; `count` includes them because the backend is just as blocked.

---@class pi.AttentionState
---@field current_tab pi.TabId
---@field current_tab_count integer
---@field total_count integer
---@field hidden_count integer Minimized requests across all tabs (the subset of `total_count`)
---@field tabs table<pi.TabId, pi.AttentionTabState>
---@field kinds table<pi.AttentionKind, integer>

local uv = vim.uv or vim.loop
local redraw_scheduled = false
local autocmds_set = false
-- True while an explicit opener (:PiAttention) is switching tabs itself: the
-- TabEnter hook must not race it and open a second request on the same screen.
local switching_tab = false
local prune_timer = nil ---@type uv.uv_timer_t?
local next_seq = 0
local autocmd_group = nil ---@type integer?

--- Global foreground dialog slot: at most ONE blocking extension dialog is on
--- screen at a time (I4). The request's own session also records
--- `session.attention.active` so per-session counts keep showing blocked; this
--- module-level slot is what actually gates opening the next request.
---@type { session: pi.Session, id: string, kind: pi.AttentionKind, close?: fun() }?
local active_slot = nil

local prune_stale_queue
local reschedule_timer
local advance_next_eligible ---@type fun(closed_session: pi.Session?): boolean

---@return pi.Session[]
local function sessions()
    local ok, manager = pcall(require, "pi.sessions.manager")
    if not ok or not manager then
        return {}
    end
    if manager.list_all then
        return manager.list_all()
    end
    return manager.list()
end

---@return integer
local function now_ms()
    return uv.now()
end

---@param session pi.Session
---@return pi.AttentionEntry[]
local function pending_entries(session)
    if not session.attention then
        session.attention = { pending = {} }
    end
    return session.attention.pending
end

local function notify_terminal_status()
    pcall(function()
        require("pi.terminal_status").schedule()
    end)
end

local function request_redraw()
    if redraw_scheduled then
        return
    end
    redraw_scheduled = true
    vim.schedule(function()
        redraw_scheduled = false
        notify_terminal_status()
        pcall(vim.cmd, "redrawstatus!")
        pcall(vim.cmd, "redrawtabline")
        require("pi.ui.sessions").request_refresh()
        local session = require("pi.sessions.manager").get()
        if session and session.chat then
            session.chat:render_statusline()
            session.chat:refresh_prompt_attention()
        end
    end)
end

local function close_timer()
    if not prune_timer then
        return
    end
    pcall(prune_timer.stop, prune_timer)
    if not prune_timer:is_closing() then
        prune_timer:close()
    end
    prune_timer = nil
end

---@return uv.uv_timer_t
local function ensure_timer()
    if prune_timer and not prune_timer:is_closing() then
        return prune_timer
    end
    prune_timer = assert(uv.new_timer())
    return prune_timer
end

---@param tab? pi.TabId|0
---@return pi.TabId
local function resolve_tab(tab)
    if tab == nil or tab == 0 then
        return vim.api.nvim_get_current_tabpage()
    end
    return tab
end

---@return integer
local function next_attention_seq()
    next_seq = next_seq + 1
    return next_seq
end

---@param title string?
---@return table?
local function decode_diff_payload(title)
    local ok, payload = pcall(vim.json.decode, title or "")
    if ok and payload and (payload.toolName == "edit" or payload.toolName == "write") then
        return payload
    end
    return nil
end

---@param session pi.Session
---@param cmd pi.RpcCommand
local function send_response(session, cmd)
    if session.rpc:is_running() then
        session.rpc:send(cmd)
    end
end

---@param session pi.Session
---@param entry pi.AttentionEntry
---@param now? integer
---@return boolean
local function is_stale(session, entry, now)
    now = now or now_ms()
    if not session.rpc:is_running() then
        return true
    end
    if session.tab ~= nil and not vim.api.nvim_tabpage_is_valid(session.tab) then
        return true
    end
    return entry.expires_at ~= nil and now >= entry.expires_at
end

---@param session pi.Session
---@param entry pi.AttentionEntry
---@param now? integer
---@return boolean
local function is_visible(session, entry, now)
    if is_stale(session, entry, now) then
        return false
    end
    local transition_seq = session.attention and session.attention.transition_seq or nil
    return transition_seq == nil or entry.seq > transition_seq
end

---@param session pi.Session
---@return boolean
local function session_registered(session)
    for _, s in ipairs(sessions()) do
        if s == session or (session.id ~= nil and s.id == session.id) then
            return true
        end
    end
    return false
end

--- A slot whose session is gone/stopped must never block the queue forever.
---@return boolean
local function slot_is_stale()
    local slot = active_slot
    if not slot then
        return false
    end
    local session = slot.session
    if not session or not session_registered(session) then
        return true
    end
    if not (session.rpc and session.rpc:is_running()) then
        return true
    end
    if session.tab ~= nil and not vim.api.nvim_tabpage_is_valid(session.tab) then
        return true
    end
    return false
end

--- Free a stale slot (e.g. its session was removed without clear_session).
---@return boolean cleared
local function prune_stale_slot()
    if not slot_is_stale() then
        return false
    end
    local slot = active_slot
    active_slot = nil
    if slot then
        local close = slot.close
        slot.close = nil
        if close then
            pcall(close)
        end
        local session = slot.session
        local active = session and session.attention and session.attention.active
        if active and active.id == slot.id then
            session.attention.active = nil
        end
    end
    request_redraw()
    return true
end

--- Record that a request is currently *shown* (its dialog is on screen).
---
--- A shown request is not in the queue any more, but the backend is just as
--- blocked, and an `ask` for the current tab opens immediately — so without
--- this the blocked session reverted to the plain busy glyph the moment the
--- user looked at another tab. Cleared when the dialog answers, is hidden or
--- times out (a hidden request re-enters the queue and counts from there).
---@param session pi.Session
---@param id string
---@param kind pi.AttentionKind
local function mark_active(session, id, kind)
    if not session.attention then
        session.attention = { pending = {} }
    end
    session.attention.active = { id = id, kind = kind }
    active_slot = { session = session, id = id, kind = kind }
    request_redraw()
end

--- Record the silent-close handle for the currently shown request.
---@param session pi.Session
---@param id string
---@param close fun()
local function attach_close(session, id, close)
    local slot = active_slot
    if slot and slot.session == session and slot.id == id then
        slot.close = close
    end
end

--- Silently close the on-screen dialog owned by `session`, if any.
--- Must be called before clearing the slot so the handle is still available.
---@param session pi.Session
local function close_active_dialog(session)
    local slot = active_slot
    if slot and slot.session == session then
        local fn = slot.close
        slot.close = nil
        if fn then
            pcall(fn)
        end
    end
end

--- Clear the shown request and (unless suppressed) auto-open the next eligible
--- queued request for the same tab / globally (FIFO by arrival seq). `auto = false`
--- is used by `on_hide` (a user-minimized float must not immediately pop another
--- dialog over their window) and by `clear_session` (which first drains its own
--- queue before advancing to another session).
---@param session pi.Session
---@param id? string only clear when this is still the shown request
---@param opts? { auto?: boolean }
local function clear_active(session, id, opts)
    local active = session.attention and session.attention.active
    local active_matched = active ~= nil and (id == nil or active.id == id)
    if active_matched then
        session.attention.active = nil
    end
    local slot = active_slot
    local slot_matched = slot ~= nil and slot.session == session and (id == nil or slot.id == id)
    if slot_matched then
        slot.close = nil
        active_slot = nil
    end
    if active_matched or slot_matched then
        request_redraw()
    end
    if slot_matched and (opts == nil or opts.auto ~= false) and advance_next_eligible then
        advance_next_eligible(session)
    end
end

---@param current_tab? pi.TabId|0
---@return pi.AttentionState
local function build_state(current_tab)
    local state = {
        current_tab = resolve_tab(current_tab),
        current_tab_count = 0,
        total_count = 0,
        hidden_count = 0,
        tabs = {},
        kinds = {},
    }

    local now = now_ms()

    local function add_count(session, minimized, kind)
        state.total_count = state.total_count + 1
        if minimized then
            state.hidden_count = state.hidden_count + 1
        end
        state.kinds[kind] = (state.kinds[kind] or 0) + 1
        if session.tab ~= nil then
            local tab_state = state.tabs[session.tab]
            if not tab_state then
                tab_state = {
                    count = 0,
                    hidden = 0,
                }
                state.tabs[session.tab] = tab_state
            end
            tab_state.count = tab_state.count + 1
            if minimized then
                tab_state.hidden = tab_state.hidden + 1
            end
        end
    end

    for _, session in ipairs(sessions()) do
        local active = session.attention and session.attention.active
        local active_id = nil ---@type string?
        if active and not is_stale(session, active, now) then
            active_id = active.id
            add_count(session, false, active.kind)
        end
        for _, entry in ipairs(pending_entries(session)) do
            if is_visible(session, entry, now) and not (active_id ~= nil and entry.id == active_id) then
                add_count(session, entry.hidden == true, entry.kind)
            end
        end
    end

    local current = state.tabs[state.current_tab]
    state.current_tab_count = current and current.count or 0
    return state
end

---@param session pi.Session
---@param entry pi.AttentionEntry
local function emit_requested(session, entry)
    local state = build_state(session.tab)
    local tab_state = (session.tab and state.tabs[session.tab]) or { count = 0 }
    pcall(vim.api.nvim_exec_autocmds, "User", {
        pattern = "PiAttentionRequested",
        modeline = false,
        data = {
            tab = session.tab,
            kind = entry.kind,
            tab_count = tab_state.count,
            total_count = state.total_count,
        },
    })
end

---@param kind pi.AttentionKind
---@return string
local function kind_label(kind)
    if kind == "diff" then
        return "diff review"
    elseif kind == "confirm" then
        return "confirmation"
    elseif kind == "select" then
        return "selection"
    elseif kind == "editor" then
        return "editor input"
    elseif kind == "ask" then
        return "answers to questions"
    end
    return "input"
end

--- Build the persistent notification id for a tab.
---@param tab? pi.TabId|0
---@return string
local function attention_notification_id(tab)
    if not tab or tab == 0 then
        return "pi-attention-background"
    end
    return "pi-attention-" .. tostring(tab)
end

--- Show a persistent attention notification for a tab.
---@param tab? pi.TabId|0
---@param msg string
---@param level integer vim.log.levels.*
function M.notify(tab, msg, level)
    Notify.dispatch(msg, level, { id = attention_notification_id(tab), timeout = 0 })
end

--- Whether the "agent finished" toast should fire for this chat.
--- Skipped while replaying history, or when the user is already looking at
--- this chat (history/prompt/attachments) or the :PiSessions list.
---@param chat pi.Chat
---@return boolean
function M.should_notify_on_completion(chat)
    if chat._history and chat._history._replaying then
        return false
    end
    if chat.has_focus and chat:has_focus() then
        return false
    end
    if require("pi.ui.sessions").has_focus() then
        return false
    end
    return true
end

--- Dismiss the persistent attention notification for a tab.
---@param tab? pi.TabId|0
function M.dismiss_notification(tab)
    local ok, snacks = pcall(require, "snacks")
    if ok and snacks and snacks.notifier and snacks.notifier.hide then
        snacks.notifier.hide(attention_notification_id(tab))
    end
end

---@param session pi.Session
---@param entry pi.AttentionEntry
local function notify_pending(session, entry)
    local suffix
    if session.tab == nil then
        suffix = " (background)"
    elseif session.tab == vim.api.nvim_get_current_tabpage() then
        suffix = ""
    else
        suffix = " in another tab"
    end
    M.notify(
        session.tab or 0,
        "Agent needs " .. kind_label(entry.kind) .. suffix .. " — run :PiAttention",
        vim.log.levels.WARN
    )
end

---@param kind pi.AttentionKind
local function notify_expired(kind)
    Notify.warn(kind_label(kind) .. " request expired")
end

---@param expires_at integer?
---@return integer?
local function remaining_timeout_ms(expires_at)
    if expires_at == nil then
        return nil
    end
    return expires_at - now_ms()
end

---@param session pi.Session
---@param msg pi.RpcEvent
---@param opts? { draft?: pi.AskAnswer[] } A draft a minimized `ask` handed back
---@return pi.AttentionEntry?
local function build_entry(session, msg, opts)
    local id = tostring(msg.id or "")
    local expires_at = type(msg.timeout) == "number" and (now_ms() + msg.timeout) or nil
    local draft = type(opts) == "table" and type(opts.draft) == "table" and opts.draft or nil

    if msg.method == "select" then
        if msg.title == "__pi_ask__" then
            return {
                id = id,
                seq = next_attention_seq(),
                kind = "ask",
                expires_at = expires_at,
                open = function()
                    local timeout = remaining_timeout_ms(expires_at)
                    if timeout ~= nil and timeout <= 0 then
                        return false
                    end
                    local Ask = require("pi.ui.ask")
                    local payload = type(msg.options) == "table" and msg.options[1] or nil
                    local req, err = Ask.decode(payload)
                    if not req then
                        -- The extension falls back to plain dialogs when the
                        -- host cannot decode the payload; never leave it blocked.
                        send_response(session, {
                            type = "extension_ui_response",
                            id = id,
                            value = vim.json.encode({ v = 1, error = "unsupported", detail = err }),
                        })
                        return true
                    end
                    -- A Lua error inside the float (a malformed `ask.keys`
                    -- entry, a failed buffer call) would otherwise leave this
                    -- entry dropped and the backend blocked forever, so the
                    -- failure is reported like an undecodable payload.
                    local finished = false
                    local ok, opened, reason, handle = pcall(Ask.open, req, {
                        timeout = timeout,
                        -- A draft from a previous minimize: the float reopens with
                        -- the answers already given instead of a blank form.
                        answers = draft,
                        on_done = function(result)
                            finished = true
                            send_response(session, {
                                type = "extension_ui_response",
                                id = id,
                                value = vim.json.encode(result),
                            })
                            clear_active(session, id)
                        end,
                        -- Hiding the float (closed by any other means) must not
                        -- answer for the user: put the request back in the queue
                        -- so :PiAttention can reopen it, and the backend keeps
                        -- waiting exactly as it did before. The draft rides along
                        -- so reopening restores what was already answered. The
                        -- slot is freed without auto-opening another request: a
                        -- different dialog popping over the window the user just
                        -- dismissed would be surprising.
                        on_hide = function(draft)
                            finished = true
                            clear_active(session, id, { auto = false })
                            M.present(session, msg, { force_queue = true, hidden = true, draft = draft })
                        end,
                    })
                    if not ok then
                        send_response(session, {
                            type = "extension_ui_response",
                            id = id,
                            value = vim.json.encode({ v = 1, error = "unsupported", detail = tostring(opened) }),
                        })
                        return true
                    end
                    -- The float is up: record it so the sessions list keeps
                    -- saying "blocked" while the user is in another tab. A
                    -- callback that already ran (a zero timeout) leaves nothing
                    -- to mark.
                    if opened and not finished then
                        mark_active(session, id, "ask")
                        if handle and handle.close then
                            attach_close(session, id, function()
                                finished = true
                                pcall(handle.close)
                            end)
                        end
                    end
                    if not opened and (reason == nil or reason == "busy") then
                        -- Another questionnaire already owns this tab's screen:
                        -- bring it forward — a float the reader cannot find is
                        -- worse than one in plain sight — and keep this request
                        -- queued so the backend stays blocked instead of being
                        -- dropped.
                        local AskModule = require("pi.ui.ask")
                        local focused = AskModule.focus_current ~= nil and AskModule.focus_current()
                        M.present(session, msg, { force_queue = true, quiet = focused })
                    elseif not opened then
                        -- Nothing to show (no questions): answer so the extension
                        -- degrades instead of re-queueing forever.
                        send_response(session, {
                            type = "extension_ui_response",
                            id = id,
                            value = vim.json.encode({ v = 1, error = "unsupported", detail = tostring(reason) }),
                        })
                    end
                    return true
                end,
            }
        end

        local payload = decode_diff_payload(msg.title)
        if payload then
            return {
                id = id,
                seq = next_attention_seq(),
                kind = "diff",
                expires_at = expires_at,
                open = function()
                    local timeout = remaining_timeout_ms(expires_at)
                    if timeout ~= nil and timeout <= 0 then
                        return false
                    end
                    if Diff.is_open and Diff.is_open() then
                        -- Defense in depth: another review is on screen outside
                        -- the attention slot; keep this request queued.
                        M.present(session, msg, { force_queue = true, quiet = true })
                        return true
                    end
                    mark_active(session, id, "diff")
                    local finished = false
                    local started, handle = Diff.open(payload, function(result)
                        if finished then
                            return
                        end
                        finished = true
                        send_response(session, { type = "extension_ui_response", id = id, value = result })
                        clear_active(session, id)
                    end, {
                        timeout = timeout,
                        -- Anchor relative tool paths at the session's own workspace
                        -- (a worktree session must never review/write the main
                        -- checkout's copy of the file).
                        cwd = session.cwd,
                        on_timeout = function()
                            if finished then
                                return
                            end
                            finished = true
                            notify_expired("diff")
                            clear_active(session, id)
                        end,
                    })
                    if
                        started == false
                        and active_slot ~= nil
                        and active_slot.session == session
                        and active_slot.id == id
                    then
                        -- Refused without invoking the callback: keep it queued.
                        finished = true
                        clear_active(session, id, { auto = false })
                        M.present(session, msg, { force_queue = true, quiet = true })
                    elseif started and not finished and handle and handle.close then
                        attach_close(session, id, function()
                            finished = true
                            pcall(handle.close)
                        end)
                    end
                    return true
                end,
            }
        end

        return {
            id = id,
            seq = next_attention_seq(),
            kind = "select",
            expires_at = expires_at,
            open = function()
                local timeout = remaining_timeout_ms(expires_at)
                if timeout ~= nil and timeout <= 0 then
                    return false
                end
                mark_active(session, id, "select")
                local finished = false
                local handle = Dialog.select({
                    title = "Select",
                    message = msg.title,
                    options = msg.options or {},
                    kind = "pi-extension-select",
                }, function(choice)
                    if finished then
                        return
                    end
                    finished = true
                    local remaining = remaining_timeout_ms(expires_at)
                    if remaining ~= nil and remaining <= 0 then
                        notify_expired("select")
                        clear_active(session, id)
                        return
                    end
                    if choice then
                        send_response(session, { type = "extension_ui_response", id = id, value = choice })
                    else
                        send_response(session, { type = "extension_ui_response", id = id, cancelled = true })
                    end
                    clear_active(session, id)
                end)
                if not finished and handle and handle.close then
                    attach_close(session, id, function()
                        finished = true
                        pcall(handle.close)
                    end)
                end
                return true
            end,
        }
    end

    if msg.method == "confirm" then
        return {
            id = id,
            seq = next_attention_seq(),
            kind = "confirm",
            expires_at = expires_at,
            open = function()
                local timeout = remaining_timeout_ms(expires_at)
                if timeout ~= nil and timeout <= 0 then
                    return false
                end
                mark_active(session, id, "confirm")
                local finished = false
                local handle = Dialog.confirm({
                    title = msg.title,
                    message = msg.message --[[@as string?]],
                }, function(confirmed)
                    if finished then
                        return
                    end
                    finished = true
                    local remaining = remaining_timeout_ms(expires_at)
                    if remaining ~= nil and remaining <= 0 then
                        notify_expired("confirm")
                        clear_active(session, id)
                        return
                    end
                    if confirmed then
                        send_response(session, { type = "extension_ui_response", id = id, confirmed = true })
                    else
                        send_response(session, { type = "extension_ui_response", id = id, cancelled = true })
                    end
                    clear_active(session, id)
                end)
                if not finished and handle and handle.close then
                    attach_close(session, id, function()
                        finished = true
                        pcall(handle.close)
                    end)
                end
                return true
            end,
        }
    end

    if msg.method == "input" or msg.method == "editor" then
        return {
            id = id,
            seq = next_attention_seq(),
            kind = msg.method,
            expires_at = expires_at,
            open = function()
                local timeout = remaining_timeout_ms(expires_at)
                if timeout ~= nil and timeout <= 0 then
                    return false
                end
                mark_active(session, id, msg.method --[[@as pi.AttentionKind]])
                local finished = false
                local handle = Dialog.input({
                    title = msg.title or "Input",
                    default = msg.prefill or msg.placeholder or "",
                    timeout = timeout,
                    on_timeout = function()
                        if finished then
                            return
                        end
                        finished = true
                        notify_expired(msg.method --[[@as pi.AttentionKind]])
                        clear_active(session, id)
                    end,
                }, function(value)
                    if finished then
                        return
                    end
                    finished = true
                    if value then
                        send_response(session, { type = "extension_ui_response", id = id, value = value })
                    else
                        send_response(session, { type = "extension_ui_response", id = id, cancelled = true })
                    end
                    clear_active(session, id)
                end)
                if not finished and handle and handle.close then
                    attach_close(session, id, function()
                        finished = true
                        pcall(handle.close)
                    end)
                end
                return true
            end,
        }
    end

    return nil
end

---@param session pi.Session
---@param predicate fun(entry: pi.AttentionEntry): boolean
---@return integer removed
local function remove_matching(session, predicate)
    local removed = 0
    local pending = pending_entries(session)
    for i = #pending, 1, -1 do
        if predicate(pending[i]) then
            table.remove(pending, i)
            removed = removed + 1
        end
    end
    return removed
end

---@param session pi.Session
function M.begin_session_transition(session)
    if not session.attention then
        session.attention = { pending = {} }
    end
    if session.attention.transition_seq ~= nil then
        return
    end
    session.attention.transition_seq = next_seq
    request_redraw()
end

---@param session pi.Session
---@param committed boolean
function M.end_session_transition(session, committed)
    local transition_seq = session.attention and session.attention.transition_seq or nil
    if transition_seq == nil then
        return
    end
    if committed then
        remove_matching(session, function(entry)
            return entry.seq <= transition_seq
        end)
    end
    session.attention.transition_seq = nil
    reschedule_timer(true)
    request_redraw()
end

---@param skip_prune? boolean
reschedule_timer = function(skip_prune)
    if prune_timer then
        pcall(prune_timer.stop, prune_timer)
    end

    local now = now_ms()
    local next_delay = nil ---@type integer?
    local has_stale = false

    for _, session in ipairs(sessions()) do
        for _, entry in ipairs(pending_entries(session)) do
            if is_stale(session, entry, now) then
                has_stale = true
            elseif entry.expires_at ~= nil then
                local delay = math.max(0, entry.expires_at - now)
                next_delay = next_delay and math.min(next_delay, delay) or delay
            end
        end
    end

    if has_stale and not skip_prune then
        prune_stale_queue()
        return
    end

    if next_delay == nil then
        return
    end

    ensure_timer():start(
        next_delay,
        0,
        vim.schedule_wrap(function()
            prune_stale_queue()
        end)
    )
end

prune_stale_queue = function()
    local removed = 0
    local now = now_ms()
    for _, session in ipairs(sessions()) do
        removed = removed
            + remove_matching(session, function(entry)
                return is_stale(session, entry, now)
            end)
    end
    reschedule_timer(true)
    if removed > 0 then
        request_redraw()
    end
end

M.prune_stale_queue = prune_stale_queue
M._prune_stale_queue = prune_stale_queue

--- Present an extension UI request right away when it can be shown without
--- taking the screen from someone else: a blocking `ask` for the current tab
--- always can (the model is stalled until it is answered), everything else only
--- while the π prompt has focus and no draft. Anything else is queued.
---@param session pi.Session
---@param msg pi.RpcEvent
---@param opts? { force_queue?: boolean, hidden?: boolean, quiet?: boolean, draft?: pi.AskAnswer[] } When
--- `force_queue` is set the request is queued even if the prompt is focused, so
--- a float the user just dismissed does not immediately reopen. `hidden`
--- additionally keeps it out of the auto-open-on-prompt-focus path: only
--- :PiAttention reopens it. `draft` carries the answers a minimized `ask` float
--- handed back, so `:PiAttention` restores them. `quiet` skips the in-editor
--- notice — used when the request is re-queued behind a questionnaire that is
--- already on screen, where a second toast would only repeat what the reader can
--- see.
---@return boolean handled
function M.present(session, msg, opts)
    local entry = build_entry(session, msg, opts)
    if not entry then
        return false
    end

    local force_queue = type(opts) == "table" and opts.force_queue == true
    if type(opts) == "table" and opts.hidden == true then
        entry.hidden = true
    end
    if type(opts) == "table" and type(opts.draft) == "table" then
        entry.draft = opts.draft
    end
    -- A blocking `ask` is not a dialog that can wait: the model cannot continue
    -- until it is answered, so gating it on prompt focus stalled the turn behind
    -- whatever window happened to be current while the agent streamed. It opens
    -- whenever its own tab is showing. Every other kind keeps the gate — popping
    -- a diff or a select over a window the user is typing in is what the queue is
    -- for.
    prune_stale_slot()
    local blocking = entry.kind == "ask" and session.tab == vim.api.nvim_get_current_tabpage()
    local prompt_ready = session.chat ~= nil and session.chat:has_prompt_focus() and not session.chat:has_draft()
    -- I4: at most one foreground dialog. When the global slot is occupied this
    -- request must queue even if it would otherwise open right away (e.g. two
    -- concurrent `__pi_subagent__` / ask selects arriving in the same tick).
    if not force_queue and not entry.hidden and (blocking or prompt_ready) and active_slot == nil then
        remove_matching(session, function(existing)
            return existing.id == entry.id
        end)
        if not entry.open() then
            notify_expired(entry.kind)
        end
        return true
    end

    remove_matching(session, function(existing)
        return existing.id == entry.id
    end)
    local pending = pending_entries(session)
    pending[#pending + 1] = entry
    reschedule_timer()
    request_redraw()
    if not (type(opts) == "table" and opts.quiet == true) then
        notify_pending(session, entry)
    end
    emit_requested(session, entry)
    return true
end

---@return pi.Session?, integer?, pi.AttentionEntry?
local function find_oldest_visible_entry()
    local best_session = nil ---@type pi.Session?
    local best_index = nil ---@type integer?
    local best_entry = nil ---@type pi.AttentionEntry?

    for _, session in ipairs(sessions()) do
        for i, entry in ipairs(pending_entries(session)) do
            if is_visible(session, entry) and (not best_entry or entry.seq < best_entry.seq) then
                best_session = session
                best_index = i
                best_entry = entry
            end
        end
    end

    return best_session, best_index, best_entry
end

--- Hidden entries are skipped here on purpose: this is the auto-open path
--- (prompt focus, a returned tab), and a request the user dismissed must not
--- pop straight back.
---@param tab pi.TabId
---@param kind? pi.AttentionKind only this request kind (nil = any)
---@return pi.Session?, integer?, pi.AttentionEntry?
local function find_oldest_visible_entry_for_tab(tab, kind)
    local best_session = nil ---@type pi.Session?
    local best_index = nil ---@type integer?
    local best_entry = nil ---@type pi.AttentionEntry?

    for _, session in ipairs(sessions()) do
        if session.tab == tab then
            for i, entry in ipairs(pending_entries(session)) do
                if
                    not entry.hidden
                    and is_visible(session, entry)
                    and (kind == nil or entry.kind == kind)
                    and (not best_entry or entry.seq < best_entry.seq)
                then
                    best_session = session
                    best_index = i
                    best_entry = entry
                end
            end
        end
    end

    return best_session, best_index, best_entry
end

--- Oldest visible non-hidden queued request for auto-advance. `tab == nil`
--- means any tab (global FIFO by arrival seq).
---@param tab? pi.TabId
---@return pi.Session?, integer?, pi.AttentionEntry?
local function find_oldest_auto_entry(tab)
    local best_session = nil ---@type pi.Session?
    local best_index = nil ---@type integer?
    local best_entry = nil ---@type pi.AttentionEntry?

    for _, session in ipairs(sessions()) do
        if tab == nil or session.tab == tab then
            for i, entry in ipairs(pending_entries(session)) do
                if
                    not entry.hidden
                    and is_visible(session, entry)
                    and (not best_entry or entry.seq < best_entry.seq)
                then
                    best_session = session
                    best_index = i
                    best_entry = entry
                end
            end
        end
    end

    return best_session, best_index, best_entry
end

---@param session pi.Session
---@param index integer
---@param entry pi.AttentionEntry
---@param opts? { switch_tab?: boolean }
---@return boolean opened
---@return boolean expired
local function open_pending_entry(session, index, entry, opts)
    prune_stale_slot()
    if active_slot ~= nil then
        return false, false
    end
    table.remove(pending_entries(session), index)
    reschedule_timer(true)
    request_redraw()

    local timeout = remaining_timeout_ms(entry.expires_at)
    if timeout ~= nil and timeout <= 0 then
        notify_expired(entry.kind)
        return false, true
    end

    if opts and opts.switch_tab and session.tab and session.tab ~= vim.api.nvim_get_current_tabpage() then
        if vim.api.nvim_tabpage_is_valid(session.tab) then
            switching_tab = true
            vim.api.nvim_set_current_tabpage(session.tab)
            switching_tab = false
        end
    end

    entry.hidden = nil

    if entry.open() then
        return true, false
    end

    notify_expired(entry.kind)
    return false, true
end

---@param closed_session pi.Session?
---@return boolean opened
local function auto_advance(closed_session)
    -- Headless Neovim reports `vim.v.exiting` as vim.NIL (not 0): only a real
    -- numeric non-zero value means Vim is actually shutting down.
    local exiting = vim.v.exiting
    if type(exiting) == "number" and exiting ~= 0 then
        return false
    end
    prune_stale_slot()
    if active_slot ~= nil then
        return false
    end
    prune_stale_queue()
    if active_slot ~= nil then
        return false
    end

    local function try_open(finder, opts)
        while true do
            local session, index, entry = finder()
            if not session or not index or not entry then
                return false
            end
            local opened, expired = open_pending_entry(session, index, entry, opts)
            if opened then
                M.dismiss_notification(session.tab or 0)
                return true
            end
            if not expired then
                return false
            end
        end
    end

    -- Same tab first (the user is already there); then the global FIFO oldest
    -- visible request, switching tabs when it belongs to another one.
    local target_tab = nil
    if closed_session and closed_session.tab ~= nil and vim.api.nvim_tabpage_is_valid(closed_session.tab) then
        target_tab = closed_session.tab
    end
    if target_tab ~= nil then
        if try_open(function()
            return find_oldest_auto_entry(target_tab)
        end, nil) then
            return true
        end
    end
    return try_open(function()
        return find_oldest_auto_entry(nil)
    end, { switch_tab = true })
end
advance_next_eligible = auto_advance

--- Open the oldest queued attention request for a tab.
--- Returns false silently when the tab has no pending visible requests.
---@param tab? pi.TabId|0
---@return boolean opened
function M.open_next_for_tab(tab)
    local target_tab = resolve_tab(tab)
    M.dismiss_notification(target_tab)
    prune_stale_slot()
    prune_stale_queue()
    if active_slot ~= nil then
        return false
    end

    while true do
        local session, index, entry = find_oldest_visible_entry_for_tab(target_tab)
        if not session or not index or not entry then
            return false
        end

        local opened, expired = open_pending_entry(session, index, entry)
        if opened then
            return true
        end
        if not expired then
            return false
        end
    end
end

--- Show a queued `ask` as soon as its own tab is on screen again.
---
--- An `ask` is the one request that does not wait for the prompt: the model is
--- stalled until it is answered, which is why it already opens on arrival while
--- its tab is showing. The same has to hold when you come *back* to a tab whose
--- request was queued while you were elsewhere — and a restored window that is
--- not the prompt never fired the prompt-focus path, so the questionnaire stayed
--- invisible while the row said "blocked". Every other kind keeps that gate: a
--- diff review or a select must not pop over a window you are typing in.
---@param tab? pi.TabId|0
---@return boolean opened
function M.open_ask_for_tab(tab)
    local target_tab = resolve_tab(tab)
    if target_tab ~= vim.api.nvim_get_current_tabpage() then
        return false
    end
    prune_stale_slot()
    prune_stale_queue()
    if active_slot ~= nil then
        return false
    end

    while true do
        local session, index, entry = find_oldest_visible_entry_for_tab(target_tab, "ask")
        if not session or not index or not entry then
            return false
        end
        local opened, expired = open_pending_entry(session, index, entry)
        if opened then
            M.dismiss_notification(target_tab)
            return true
        end
        if not expired then
            return false
        end
    end
end

--- Open the oldest queued attention request, switching to its tab if needed.
---@return boolean opened
function M.open_next()
    M.dismiss_notification(resolve_tab(nil))
    M.dismiss_notification(0)
    prune_stale_slot()
    prune_stale_queue()
    if active_slot ~= nil then
        return false
    end

    local expired = false

    while true do
        local session, index, entry = find_oldest_visible_entry()
        if not session or not index or not entry then
            if not expired then
                Notify.info("No pending π requests")
            end
            return false
        end

        local opened, entry_expired = open_pending_entry(session, index, entry, { switch_tab = true })
        if opened then
            return true
        end
        if not entry_expired then
            return false
        end
        expired = expired or entry_expired
    end
end

--- Remove all queued requests for a session, and free the foreground slot if
--- that session owned it. Other sessions' queued requests may then auto-open.
---@param session pi.Session
function M.clear_session(session)
    local owned_slot = active_slot ~= nil and active_slot.session == session
    -- Silently close the dialog this session is showing before freeing the
    -- slot: leaving it on screen while auto-advancing would put two blocking
    -- dialogs up at once (I4) and a later answer on the stale dialog would
    -- answer an already-cancelled request.
    close_active_dialog(session)
    clear_active(session, nil, { auto = false })
    local pending = pending_entries(session)
    local removed = #pending
    if removed > 0 then
        -- Cancel each queued request before dropping it: the backend is blocked
        -- in ctx.ui.*() until it receives an extension_ui_response, and dropping
        -- the queue without one would leave it waiting forever.
        for _, entry in ipairs(pending) do
            send_response(session, { type = "extension_ui_response", id = entry.id, cancelled = true })
        end
        session.attention.pending = {}
        reschedule_timer(true)
        request_redraw()
    end
    if owned_slot and advance_next_eligible then
        advance_next_eligible(session)
    end
end

--- Count active attention requests for a tab.
--- Pass nil or 0 for the current tab.
---@param tab? pi.TabId|0
---@return integer
function M.count(tab)
    return build_state(tab).current_tab_count
end

--- Count active attention requests across all tabs.
---@return integer
function M.total_count()
    return build_state().total_count
end

--- Count the requests in a tab that the user minimized (an `ask` closed with
--- `hide`). They count as pending — the backend is blocked — but nothing
--- reopens them except `:PiAttention`.
--- Pass nil or 0 for the current tab.
---@param tab? pi.TabId|0
---@return integer
function M.hidden_count(tab)
    local state = build_state(tab)
    local current = state.tabs[state.current_tab]
    return current and current.hidden or 0
end

--- Pending requests of ONE session, counted by kind.
---
--- A `:PiSessions` row carries one status glyph per session, so the row must
--- read that session's own queue rather than its tab's: a detached parent (the
--- tab is gone while a sub-session is being viewed) keeps its counting, and two
--- sessions that share a tab — the parent row plus the row of a tab viewing one
--- of its children — never lend each other their requests. Hiding a request
--- (`:q` on the ask float) does not answer it, so it still counts: the backend
--- is still blocked. A request that is currently *shown* counts too — it is out
--- of the queue, but the model is waiting on it just the same.
---@param session pi.Session
---@return { count: integer, ask: integer } kinds `count` is every visible
---   pending request (what the tab counter would have reported for an attached
---   session), `ask` the subset that blocks the model on a questionnaire.
function M.session_kinds(session)
    local count, ask = 0, 0
    local now = now_ms()
    local active = session.attention and session.attention.active
    local active_id = nil ---@type string?
    if active and not is_stale(session, active, now) then
        active_id = active.id
        count = count + 1
        if active.kind == "ask" then
            ask = ask + 1
        end
    end
    for _, entry in ipairs(pending_entries(session)) do
        if is_visible(session, entry, now) and not (active_id ~= nil and entry.id == active_id) then
            count = count + 1
            if entry.kind == "ask" then
                ask = ask + 1
            end
        end
    end
    return { count = count, ask = ask }
end

---@param tab? pi.TabId|0
---@return boolean
function M.has_attention(tab)
    return M.count(tab) > 0
end

--- Return a snapshot of the current attention state.
---@param current_tab? pi.TabId|0
---@return pi.AttentionState
function M.state(current_tab)
    return build_state(current_tab)
end

--- Backwards-compatible alias for global count.
---@return integer
function M.pending_count()
    return M.total_count()
end

--- Test hook: reset module-level state (foreground slot, seq, timers, autocmds).
function M._reset()
    close_timer()
    if active_slot and active_slot.close then
        pcall(active_slot.close)
    end
    active_slot = nil
    next_seq = 0
    redraw_scheduled = false
    switching_tab = false
    if autocmd_group then
        pcall(vim.api.nvim_del_augroup_by_id, autocmd_group)
        autocmd_group = nil
    end
    autocmds_set = false
end

function M.setup_autocmds()
    if autocmds_set then
        return
    end
    autocmds_set = true
    autocmd_group = vim.api.nvim_create_augroup("PiAttention", { clear = true })

    vim.api.nvim_create_autocmd("TabEnter", {
        group = autocmd_group,
        callback = function()
            request_redraw()
            -- Coming back to a tab that is blocked on a questionnaire shows it
            -- at once (the rule that opens an ask on arrival applies to the
            -- return too), whatever window the tab restores. An explicit
            -- :PiAttention is switching tabs itself and opens its own request.
            if not switching_tab then
                M.open_ask_for_tab(vim.api.nvim_get_current_tabpage())
            end
        end,
    })

    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = autocmd_group,
        callback = function()
            close_timer()
        end,
    })
end

return M
