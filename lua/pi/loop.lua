--- Session-scoped timed loops (core state machine, scheduling and parsing).
---
--- Pure Lua module: no top-level UI/manager requires, no LLM tools and no
--- backend extension. Persistence I/O lives in `pi.loop_store`, which is
--- required lazily only when persistence is actually used. All state is kept per
--- session object in a module-local registry; returned loop tables are
--- snapshots/copies.

local M = {}

local uv = vim.uv or vim.loop

local MIN_INTERVAL_MS = 60000
local DEFAULT_INTERVAL_MS = 600000
local DEFAULT_SELF_PACED_MIN_MS = 60000
local DEFAULT_SELF_PACED_MAX_MS = 3600000
local MAX_TTL_MS = 30 * 24 * 60 * 60 * 1000
local MAX_ACTIVE_LOOPS = 50
local DEFAULT_MAX_CONSECUTIVE_FAILURES = 3
local DEFAULT_KEEP_ROUNDS = 5
local BUSY_FALLBACK_MS = 30000

--- Prefix of the private RPC prompt that asks the bundled title extension
--- (`extensions/title.ts`) to name this session from a loop prompt.
---
--- A fresh-context loop runs every round in a child session, so the parent never
--- completes a turn and the extension's usual `turn_end`/`agent_settled` phases
--- never fire — `:PiSessions` would show `(unnamed)` for the whole loop. The
--- prompt travels as an ordinary `prompt` RPC command the extension's `input`
--- handler always consumes (`{ action = "handled" }`), so it creates no user
--- message and no agent run. Must stay byte-identical to
--- `LOOP_TITLE_TRIGGER_PREFIX` in `extensions/title-core.ts`.
local TITLE_TRIGGER_PREFIX = "__pi2_internal_loop_title__ "

local UNIT_MS = {
    s = 1000,
    m = 60000,
    h = 3600000,
    d = 86400000,
}

local LOCAL_COMMANDS = {
    ["/loop"] = true,
    ["/new"] = true,
    ["/tree"] = true,
    ["/fork"] = true,
    ["/clone"] = true,
}

local MANAGEMENT_COMMANDS = {
    list = true,
    status = true,
    pause = true,
    resume = true,
    run = true,
    stop = true,
}

---@class pi.Loop
---@field id string 8-char lowercase hex, unique among active loops in a session
---@field title? string Deterministic display title derived from the prompt
---@field title_source? "prompt"|"user"|"auto" Where `title` came from
---@field prompt string
---@field prompt_source "literal"|"project"|"user"|"builtin"
---@field prompt_path? string
---@field prompt_truncated? boolean
---@field interval_ms? integer Interval loops only (nil for cron/at loops)
---@field pace "fixed"|"auto" Pacing mode (default fixed)
---@field self_paced boolean True when pace is "auto"
---@field context "reuse"|"fresh" Per-round context mode (always present)
---@field round_session_id? string Session id of the current/most recent round
---@field round_session_file? string Session file of the current/most recent round
---@field round_status? "running"|"completed"|"failed"|"aborted"|"interrupted" Status of the current/most recent round
---@field cron? string Canonical 5-field cron expression for cron/at loops
---@field tz? string Effective IANA timezone for cron loops (nil = local timezone)
---@field next_wall_ms? integer Next scheduled wall-clock occurrence (epoch ms)
---@field created_at integer
---@field expires_at integer
---@field max_iterations? integer
---@field iterations integer
---@field state "waiting"|"running"|"paused"
---@field next_due_at? integer
---@field paused_reason? string
---@field last_started_at? integer
---@field last_settled_at? integer
---@field consecutive_failures integer
---@field until_marker? string
---@field last_delay_ms? integer Last self-paced delay in milliseconds
---@field last_delay_reason? string Reason reported with the last marker delay
---@field last_paced_at? integer Monotonic ms when the last self-paced delay was recorded
---@field last_delay_source? "marker"|"clamp"|"fallback"|"extra"
---@field workspace? string Project working directory the loop was started from

---@class pi.LoopSummaryActiveRound
---@field iteration integer
---@field status string
---@field started_at? integer Monotonic loop clock ms when the round started
---@field title? string

---@class pi.LoopSummary
---@field total integer
---@field waiting integer
---@field running integer
---@field paused integer
---@field next_due_at? integer Earliest waiting due time
---@field active_round? pi.LoopSummaryActiveRound Active fresh-context round, when one is running

---@class pi.LoopInternal
---@field id string
---@field title? string
---@field title_source? "prompt"|"user"|"auto"
---@field prompt string
---@field prompt_source "literal"|"project"|"user"|"builtin"
---@field prompt_path? string
---@field prompt_truncated? boolean
---@field interval_ms? integer
---@field pace "fixed"|"auto"
---@field context "reuse"|"fresh"
---@field round_session_id? string
---@field round_session_file? string
---@field round_status? "running"|"completed"|"failed"|"aborted"|"interrupted"
---@field cron? string
---@field tz? string
---@field next_wall_ms? integer
---@field created_at integer
---@field expires_at integer
---@field max_iterations? integer
---@field iterations integer
---@field state "waiting"|"running"|"paused"
---@field next_due_at? integer
---@field paused_reason? string
---@field last_started_at? integer
---@field last_settled_at? integer
---@field consecutive_failures integer
---@field until_marker? string
---@field last_delay_ms? integer
---@field last_delay_reason? string
---@field last_paced_at? integer
---@field last_delay_source? "marker"|"clamp"|"fallback"|"extra"
---@field workspace? string Project working directory the loop was started from
---@field _self_paced_warn_source? "marker"|"clamp"|"fallback"
---@field _seq integer
---@field pending_extra boolean
---@field pending_extra_at? integer
---@field _next_local? { year: integer, month: integer, day: integer, hour: integer, min: integer, sec: integer }
---@field _next_jitter_ms? integer

---@class pi.LoopActiveRun
---@field loop_id string
---@field iteration? integer
---@field title? string
---@field started_at_wall? integer
---@field token integer
---@field kind "scheduled"|"extra"
---@field context "reuse"|"fresh"
---@field owner "parent"|"round"
---@field round_handle? table Handle returned by `pi.subsessions.spawn_round` for fresh rounds
---@field round_session_id? string Child session id of the active fresh round
---@field preserve_due_at? integer
---@field preserve_wall_ms? integer
---@field was_paused boolean
---@field restore_paused_reason? string

---@class pi.LoopSessionState
---@field session pi.Session
---@field loops table<string, pi.LoopInternal>
---@field next_seq integer
---@field next_token integer
---@field timer? uv.uv_timer_t
---@field active_run? pi.LoopActiveRun
---@field running_loop_id? string
---@field owner_key? string Persistence key this state was last saved to or restored from
---@field dirty boolean
---@field processing boolean
---@field process_pending boolean
---@field epoch integer
---@field _invalid? boolean

---@type table<pi.Session, pi.LoopSessionState>
local sessions = {}

---@type fun(session: pi.Session)[]
local listeners = {}

---@type { fn?: fun(): integer|nil }
local clock = { fn = nil }

---@type { fn?: fun(): integer|nil }
local wall_clock = { fn = nil }

---@type { fn?: fun(zone: string|nil): pi.TzProvider|nil, string|nil }
local tz_provider_override = { fn = nil }

---@type { fn?: fun(max: integer): number }
local random_override = { fn = nil }

local sweep_started = false

---@type table<string, boolean>
local persist_warned = {}

---@type fun(state: pi.LoopSessionState, session: pi.Session, now: integer)|nil
local process_session = nil

---@type fun(state: pi.LoopSessionState, session: pi.Session, now: integer)|nil
local commit = nil

---@type fun(state: pi.LoopSessionState, now: integer)|nil
local arm_timer = nil

---@type fun(state: pi.LoopSessionState, session: pi.Session, loop: pi.LoopInternal, kind: "scheduled"|"extra", now: integer)|nil
local start_loop = nil

---@type fun(kind: "info"|"warn"|"error", message: string)
local notify

---@type fun(value: any): boolean
local is_finite_num

---@type fun(ms: integer): string
local format_duration

---@return integer
local function default_now_ms()
    return math.floor(uv.hrtime() / 1e6)
end

---@return integer
local function current_ms()
    if clock.fn then
        local value = clock.fn()
        if type(value) == "number" then
            return math.floor(value)
        end
    end
    return default_now_ms()
end

---@return integer
local function default_wall_ms()
    if type(uv.gettimeofday) == "function" then
        local ok, sec, usec = pcall(uv.gettimeofday)
        if ok and type(sec) == "number" and type(usec) == "number" then
            return math.floor(sec * 1000 + usec / 1000)
        end
    end
    local ok, seconds = pcall(os.time)
    if ok and type(seconds) == "number" then
        return math.floor(seconds) * 1000
    end
    return 0
end

---@return integer
local function wall_now_ms()
    if wall_clock.fn then
        local ok, value = pcall(wall_clock.fn)
        if ok and type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge then
            return math.floor(value)
        end
    end
    return default_wall_ms()
end

---@return table
local function loop_config()
    local ok, Config = pcall(require, "pi.config")
    if ok and type(Config) == "table" and type(Config.options) == "table" then
        local cfg = Config.options.loop
        if type(cfg) == "table" then
            return cfg
        end
    end
    return {}
end

---@return integer
local function default_interval_ms()
    local value = loop_config().default_interval_ms
    if type(value) == "number" and value == value and value > 0 and value < math.huge then
        local ms = math.floor(value)
        if ms < MIN_INTERVAL_MS then
            return MIN_INTERVAL_MS
        end
        return ms
    end
    return DEFAULT_INTERVAL_MS
end

---@return integer
local function max_consecutive_failures()
    local value = loop_config().max_consecutive_failures
    if type(value) == "number" and value == value and value >= 1 and value < math.huge then
        return math.floor(value)
    end
    return DEFAULT_MAX_CONSECUTIVE_FAILURES
end

---@return "reuse"|"fresh"
local function config_context()
    if loop_config().context == "fresh" then
        return "fresh"
    end
    return "reuse"
end

---@return integer
local function keep_rounds()
    local value = loop_config().keep_rounds
    if
        type(value) == "number"
        and value == value
        and value >= 0
        and value < math.huge
        and value == math.floor(value)
    then
        return math.floor(value)
    end
    return DEFAULT_KEEP_ROUNDS
end

---@return table?
local function get_subsessions()
    local ok, Sub = pcall(require, "pi.subsessions")
    if ok and type(Sub) == "table" then
        return Sub
    end
    return nil
end

--- Lazily loaded presentation helpers (`pi.loop_present`); never loaded at
--- module load or from the setup path.
---@return table?
local function get_present()
    local ok, Present = pcall(require, "pi.loop_present")
    if ok and type(Present) == "table" then
        return Present
    end
    return nil
end

--- Lazily loaded history journal (`pi.loop_history`).
---@return table?
local function get_history()
    local ok, History = pcall(require, "pi.loop_history")
    if ok and type(History) == "table" then
        return History
    end
    return nil
end

--- Lazily loaded read-only loop projection (`pi.loop_view`); never loaded at
--- module load or from the setup path.
---@return table?
local function get_view()
    local ok, View = pcall(require, "pi.loop_view")
    if ok and type(View) == "table" then
        return View
    end
    return nil
end

--- Persistence enabled check from the loop store (read lazily).
---@return boolean
local function history_enabled()
    local ok, Store = pcall(require, "pi.loop_store")
    if not ok or type(Store) ~= "table" then
        return false
    end
    if type(Store.enabled) == "function" then
        local ok_en, enabled = pcall(Store.enabled)
        if not ok_en or not enabled then
            return false
        end
    end
    return true
end

---@param session pi.Session?
---@param state pi.LoopSessionState?
---@return string?
local function history_key(session, state)
    local ok, Store = pcall(require, "pi.loop_store")
    if ok and type(Store) == "table" and type(Store.key_for_session) == "function" and session ~= nil then
        local ok_key, key = pcall(Store.key_for_session, session)
        if ok_key and type(key) == "string" and key ~= "" then
            return key
        end
    end
    if state and type(state.owner_key) == "string" and state.owner_key ~= "" then
        return state.owner_key
    end
    return nil
end

---@param state pi.LoopSessionState?
---@param method string
---@param payload table
local function queue_history(state, method, payload)
    if not state then
        return
    end
    state.pending_history = state.pending_history or {}
    state.pending_history[#state.pending_history + 1] = { method = method, payload = payload }
    if #state.pending_history > 64 then
        table.remove(state.pending_history, 1)
    end
end

--- Record one fact in the per-owner history journal. Fails softly (returns
--- false) and queues until an owner key is known (a brand-new session may only
--- report its `session_file` after `get_state`).
---@param session pi.Session?
---@param state pi.LoopSessionState?
---@param method string
---@param payload table
---@return boolean
local function history_record(session, state, method, payload)
    if not history_enabled() then
        return false
    end
    local History = get_history()
    if not History or type(History[method]) ~= "function" then
        return false
    end
    local key = history_key(session, state)
    if not key then
        queue_history(state, method, payload)
        return false
    end
    local ok, result = pcall(History[method], key, payload)
    return ok and result == true
end

---@param session pi.Session?
---@param state pi.LoopSessionState?
local function flush_pending_history(session, state)
    if not state or type(state.pending_history) ~= "table" or #state.pending_history == 0 then
        return
    end
    if not history_enabled() then
        return
    end
    local History = get_history()
    if not History then
        return
    end
    local key = history_key(session, state)
    if not key then
        return
    end
    local pending = state.pending_history
    state.pending_history = {}
    for _, item in ipairs(pending) do
        local fn = type(item) == "table" and History[item.method] or nil
        if type(fn) == "function" then
            pcall(fn, key, item.payload)
        end
    end
end

---@param loop table
---@param fallback? string
---@return string
local function loop_title(loop, fallback)
    if type(loop) == "table" and type(loop.title) == "string" and loop.title ~= "" then
        return loop.title
    end
    if type(fallback) == "string" and fallback ~= "" then
        return fallback
    end
    local Present = get_present()
    if Present and type(Present.title_from_prompt) == "function" and type(loop) == "table" then
        local ok, title = pcall(Present.title_from_prompt, loop.prompt or "", 48)
        if ok and type(title) == "string" and title ~= "" then
            return title
        end
    end
    return "Fresh loop"
end

---@param ms integer
---@return string
local function short_duration(ms)
    local Present = get_present()
    if Present and type(Present.format_duration) == "function" then
        local ok, text = pcall(Present.format_duration, ms)
        if ok and type(text) == "string" and text ~= "" then
            return text
        end
    end
    if type(ms) ~= "number" or ms < 0 or ms ~= ms then
        ms = 0
    end
    local total = math.floor(ms / 1000)
    if total < 60 then
        return tostring(total) .. "s"
    end
    local minutes = math.floor(total / 60)
    if minutes < 60 then
        return tostring(minutes) .. "m"
    end
    local hours = math.floor(minutes / 60)
    local rem = minutes % 60
    if hours < 24 then
        return rem > 0 and (tostring(hours) .. "h" .. tostring(rem) .. "m") or (tostring(hours) .. "h")
    end
    return tostring(math.floor(hours / 24)) .. "d" .. tostring(hours % 24) .. "h"
end

---@param text any
---@param kind "headline"|"excerpt"
---@return string?
local function present_text(text, kind)
    if type(text) ~= "string" or vim.trim(text) == "" then
        return nil
    end
    local Present = get_present()
    if Present and type(Present[kind]) == "function" then
        local ok, value = pcall(Present[kind], text)
        if ok and type(value) == "string" and value ~= "" then
            return value
        end
    end
    local flat = vim.trim(text:gsub("[\r\n]+", " "))
    if flat == "" then
        return nil
    end
    if #flat > 160 then
        flat = flat:sub(1, 160) .. "…"
    end
    return flat
end

--- Record and render one fresh-loop lifecycle event. The chat gets a
--- structured event through `chat.add_loop_event` when available (falling back
--- to a plain notice only for test doubles/old chat layers).
---@param session pi.Session?
---@param state pi.LoopSessionState?
---@param loop pi.LoopInternal|table
---@param kind string
---@param severity "info"|"ok"|"warn"|"error"
---@param message string
---@param extra? table
local function emit_loop_event(session, state, loop, kind, severity, message, extra)
    if not loop or loop.context ~= "fresh" then
        return
    end
    local event = {
        at = wall_now_ms(),
        loop_id = loop.id,
        kind = kind,
        severity = severity,
        message = message,
        title = loop.title,
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            if event[k] == nil then
                event[k] = v
            end
        end
    end
    history_record(session, state, "record_event", event)
    local chat = session and session.chat
    if not chat then
        return
    end
    if type(chat.add_loop_event) == "function" then
        pcall(chat.add_loop_event, chat, event)
    elseif type(chat.add_notice) == "function" then
        pcall(chat.add_notice, chat, message)
    end
end

--- Number of rounds currently recorded for one fresh loop in the journal.
---@param session pi.Session?
---@param state pi.LoopSessionState?
---@param loop_id string
---@return integer
local function history_round_count(session, state, loop_id)
    if not history_enabled() then
        return 0
    end
    local key = history_key(session, state)
    local History = get_history()
    if not key or not History or type(History.read) ~= "function" then
        return 0
    end
    local ok, snapshot = pcall(History.read, key)
    if not ok or type(snapshot) ~= "table" then
        return 0
    end
    local list = type(snapshot.rounds) == "table" and snapshot.rounds[loop_id] or nil
    return type(list) == "table" and #list or 0
end

---@param session pi.Session?
---@return string?
local function session_model(session)
    if type(session) ~= "table" then
        return nil
    end
    ---@param ref any
    ---@return string?
    local function ref_text(ref)
        if type(ref) == "table" and type(ref.provider) == "string" and type(ref.id) == "string" then
            if ref.provider ~= "" and ref.id ~= "" then
                return ref.provider .. "/" .. ref.id
            end
        end
        return nil
    end
    local pin = type(session.pinned_config) == "table" and session.pinned_config or nil
    local label = pin and ref_text(pin.model) or nil
    if label then
        return label
    end
    local state = type(session.model_state) == "table" and session.model_state or nil
    if state then
        label = ref_text(state.model)
        if label then
            return label
        end
        if type(state.model) == "string" and state.model ~= "" then
            return state.model
        end
    end
    return nil
end

---@param session pi.Session?
---@return string?
local function session_thinking(session)
    if type(session) ~= "table" then
        return nil
    end
    local pin = type(session.pinned_config) == "table" and session.pinned_config or nil
    if pin and type(pin.thinking_level) == "string" and pin.thinking_level ~= "" then
        return pin.thinking_level
    end
    local state = type(session.model_state) == "table" and session.model_state or nil
    if state and type(state.thinkingLevel) == "string" and state.thinkingLevel ~= "" then
        return state.thinkingLevel
    end
    return nil
end

--- Ledger context a round record keeps so its descriptor stays openable and
--- readable after `keep_rounds` trimmed the sub-session manifest.
---@param session pi.Session?
---@return table
local function round_scope(session)
    local scope = {}
    if type(session) == "table" and type(session.cwd) == "string" and session.cwd ~= "" then
        scope.workspace = session.cwd
    end
    scope.model = session_model(session)
    scope.thinking_level = session_thinking(session)
    return scope
end

---@param session pi.Session?
---@param state pi.LoopSessionState?
---@param loop table
---@param opts? { iteration?: integer, round_session_id?: string, round_session_file?: string, started_at?: integer }
local function record_round_started(session, state, loop, opts)
    opts = type(opts) == "table" and opts or {}
    local iteration = tonumber(opts.iteration) or (type(loop) == "table" and tonumber(loop.iterations)) or 0
    if type(loop) ~= "table" or type(loop.id) ~= "string" or iteration <= 0 then
        return false
    end
    local scope = round_scope(session)
    local session_id = type(opts.round_session_id) == "string" and opts.round_session_id ~= "" and opts.round_session_id
        or nil
    local session_file = nil
    if type(opts.round_session_file) == "string" and opts.round_session_file ~= "" then
        session_file = opts.round_session_file
    end
    return history_record(session, state, "record_round", {
        loop_id = loop.id,
        iteration = iteration,
        status = "running",
        title = loop_title(loop),
        session_id = session_id,
        session_file = session_file,
        round_session_id = session_id,
        round_session_file = session_file,
        started_at = opts.started_at or wall_now_ms(),
        workspace = scope.workspace,
        model = scope.model,
        thinking_level = scope.thinking_level,
    })
end

---@param session pi.Session?
---@param state pi.LoopSessionState?
---@param loop_id string
---@param iteration integer
---@param status "completed"|"failed"|"aborted"|"interrupted"
---@param opts? table
---@return string? headline
---@return string? excerpt
local function record_round_settled(session, state, loop_id, iteration, status, opts)
    opts = type(opts) == "table" and opts or {}
    if type(loop_id) ~= "string" or loop_id == "" or type(iteration) ~= "number" or iteration <= 0 then
        return nil, nil
    end
    local headline = opts.headline or present_text(opts.final_text, "headline")
    local excerpt = opts.excerpt or present_text(opts.final_text, "excerpt")
    local error_text = opts.error
    if type(error_text) == "string" and error_text ~= "" then
        local flat = vim.trim(error_text:gsub("[\r\n]+", " "))
        error_text = #flat > 240 and (flat:sub(1, 240) .. "…") or flat
    else
        error_text = nil
    end
    history_record(session, state, "record_round", {
        loop_id = loop_id,
        iteration = iteration,
        status = status,
        title = opts.title,
        session_id = opts.round_session_id,
        session_file = opts.round_session_file,
        round_session_id = opts.round_session_id,
        round_session_file = opts.round_session_file,
        started_at = opts.started_at,
        settled_at = opts.settled_at or wall_now_ms(),
        duration_ms = opts.duration_ms,
        headline = headline,
        excerpt = excerpt,
        error = error_text,
        usage = opts.usage,
        backfilled = opts.backfilled,
        workspace = opts.workspace or round_scope(session).workspace,
        model = opts.model or round_scope(session).model,
        thinking_level = opts.thinking_level or round_scope(session).thinking_level,
    })
    return headline, excerpt
end

--- Replay the most recent stored loop events into a freshly loaded chat.
--- Callers pass the folded event map from `pi.loop_history.read` so this is a
--- pure render step (no extra disk read, no duplicate recording).
---@param session pi.Session?
---@param events table[]
---@param limit? integer
local function replay_loop_events(session, events, limit)
    local chat = session and session.chat
    if not chat or type(events) ~= "table" or #events == 0 then
        return
    end
    table.sort(events, function(a, b)
        local aa = type(a) == "table" and tonumber(a.at) or 0
        local bb = type(b) == "table" and tonumber(b.at) or 0
        if aa ~= bb then
            return aa < bb
        end
        return tostring(a.id or "") < tostring(b.id or "")
    end)
    limit = tonumber(limit) or 8
    local start = math.max(1, #events - limit + 1)
    for i = start, #events do
        local event = events[i]
        if type(chat.add_loop_event) == "function" then
            pcall(chat.add_loop_event, chat, event)
        elseif type(chat.add_notice) == "function" and type(event.message) == "string" then
            pcall(chat.add_notice, chat, event.message)
        end
    end
end

---@param session pi.Session
---@param loop_id string
local function trim_loop_rounds(session, loop_id)
    local Sub = get_subsessions()
    if Sub and type(Sub.trim_rounds) == "function" then
        pcall(Sub.trim_rounds, session, loop_id, keep_rounds())
    end
end

---@param session pi.Session
local function clear_loop_rounds(session)
    if session == nil then
        return
    end
    local Sub = get_subsessions()
    if Sub and type(Sub.clear_rounds) == "function" then
        pcall(Sub.clear_rounds, session)
    end
end

---@param session pi.Session
---@param text string
local function add_ui_notice(session, text)
    local chat = session and session.chat
    if chat and type(chat.add_notice) == "function" then
        pcall(chat.add_notice, chat, text)
    end
end

---@param state pi.LoopSessionState
---@param reason string
local function cancel_fresh_active_run(state, reason)
    if not state then
        return
    end
    local ar = state.active_run
    if not ar or ar.context ~= "fresh" then
        return
    end
    local loop = state.loops and state.loops[ar.loop_id] or nil
    local session_id = (loop and loop.round_session_id) or ar.round_session_id
    local handle = ar.round_handle
    state.active_run = nil
    state.running_loop_id = nil
    state.dirty = true
    if loop then
        loop.round_status = "interrupted"
    end
    local cancelled = false
    if type(handle) == "table" and type(handle.cancel) == "function" then
        cancelled = pcall(handle.cancel, reason)
    end
    if not cancelled then
        local Sub = get_subsessions()
        if Sub and type(Sub.interrupt_round) == "function" and type(session_id) == "string" and session_id ~= "" then
            pcall(Sub.interrupt_round, session_id, reason)
        end
    end
end

---@param session pi.Session
---@param loop pi.LoopInternal
---@param iteration integer
---@return string
local function build_fresh_prompt(session, loop, iteration)
    local max_text = loop.max_iterations and ("/" .. tostring(loop.max_iterations)) or ""
    local lines = {
        string.format("Loop %s — iteration %d%s", loop.id, iteration, max_text),
        "context=fresh",
        "workspace: " .. tostring(session and session.cwd or ""),
    }
    if type(loop.until_marker) == "string" and loop.until_marker ~= "" then
        lines[#lines + 1] = "until: " .. loop.until_marker
    end
    lines[#lines + 1] =
        "This round runs in a fresh context with no parent conversation history. Carry state forward through workspace files and git (commits/diffs) so the next round can continue from them."
    lines[#lines + 1] = ""
    lines[#lines + 1] = loop.prompt
    return table.concat(lines, "\n")
end

---@param value any
---@return boolean
local function is_positive_integer(value)
    return is_finite_num(value) and value > 0 and value == math.floor(value)
end

---@return { min_ms: integer, max_ms: integer }
local function self_paced_bounds()
    local cfg = loop_config().self_paced
    local min_ms = DEFAULT_SELF_PACED_MIN_MS
    local max_ms = DEFAULT_SELF_PACED_MAX_MS
    if type(cfg) == "table" then
        if is_positive_integer(cfg.min_interval_ms) then
            min_ms = math.floor(cfg.min_interval_ms)
        end
        if is_positive_integer(cfg.max_interval_ms) then
            max_ms = math.floor(cfg.max_interval_ms)
        end
    end
    if min_ms > max_ms then
        return { min_ms = DEFAULT_SELF_PACED_MIN_MS, max_ms = DEFAULT_SELF_PACED_MAX_MS }
    end
    return { min_ms = min_ms, max_ms = max_ms }
end

---@return table?
local function get_marker()
    local ok, Marker = pcall(require, "pi.loop_marker")
    if
        ok
        and type(Marker) == "table"
        and type(Marker.parse) == "function"
        and type(Marker.resolve_delay) == "function"
    then
        return Marker
    end
    return nil
end

---@param requested_ms integer|nil
---@param loop pi.LoopInternal
---@param bounds { min_ms: integer, max_ms: integer }
---@return integer, "marker"|"clamp"|"fallback"
local function resolve_self_paced_delay(requested_ms, loop, bounds)
    local fallback_ms = loop.interval_ms or default_interval_ms()
    local Marker = get_marker()
    if Marker then
        return Marker.resolve_delay(requested_ms, fallback_ms, bounds.min_ms, bounds.max_ms)
    end
    local delay = requested_ms or fallback_ms
    local source = requested_ms and "marker" or "fallback"
    if delay < bounds.min_ms then
        delay = bounds.min_ms
        if source == "marker" then
            source = "clamp"
        end
    elseif delay > bounds.max_ms then
        delay = bounds.max_ms
        if source == "marker" then
            source = "clamp"
        end
    end
    return delay, source
end

---@param loop pi.LoopInternal
---@param info table
---@return table|nil, string|nil
local function parse_self_paced_marker(loop, info)
    if loop.pace ~= "auto" then
        return nil, nil
    end
    local text = info.final_text
    if type(text) ~= "string" then
        return nil, "missing"
    end
    local Marker = get_marker()
    if not Marker then
        return nil, "unavailable"
    end
    local ok, parsed, err = pcall(Marker.parse, text)
    if not ok then
        return nil, "invalid"
    end
    if not parsed then
        return nil, err or "invalid"
    end
    return parsed, nil
end

---@param loop pi.LoopInternal
---@param info table
---@param now integer
---@return boolean removed
local function finish_self_paced_extra(loop, info, now)
    local parsed = parse_self_paced_marker(loop, info)
    if parsed and parsed.action == "stop" then
        return true
    end
    local bounds = self_paced_bounds()
    local requested = nil
    local reason = nil
    if parsed and parsed.action == "delay" then
        requested = parsed.delay_ms
        reason = parsed.reason
    end
    local delay = resolve_self_paced_delay(requested, loop, bounds)
    loop.last_delay_ms = delay
    loop.last_delay_reason = reason
    loop.last_paced_at = now
    loop.last_delay_source = "extra"
    return false
end

---@param loop pi.LoopInternal
---@param info table
---@param now integer
---@return "stop"|"scheduled"
local function apply_self_paced_schedule(loop, info, now)
    local parsed, parse_err = parse_self_paced_marker(loop, info)
    if parsed and parsed.action == "stop" then
        return "stop"
    end
    local bounds = self_paced_bounds()
    local requested = nil
    local reason = nil
    if parsed and parsed.action == "delay" then
        requested = parsed.delay_ms
        reason = parsed.reason
    end
    local delay, source = resolve_self_paced_delay(requested, loop, bounds)
    loop.last_delay_ms = delay
    loop.last_delay_reason = reason
    loop.last_paced_at = now
    loop.last_delay_source = source
    local previous_warn = loop._self_paced_warn_source
    if source == "marker" then
        loop._self_paced_warn_source = nil
    elseif source == "fallback" then
        if previous_warn ~= "fallback" then
            local detail = parse_err or "marker invalid"
            notify(
                "warn",
                string.format(
                    "Loop %s: self-paced marker %s; fallback delay %s (%dms)",
                    loop.id,
                    tostring(detail),
                    format_duration(delay),
                    delay
                )
            )
        end
        loop._self_paced_warn_source = "fallback"
    elseif source == "clamp" then
        if previous_warn ~= "clamp" then
            notify(
                "warn",
                string.format("Loop %s: self-paced delay clamped to %s (%dms)", loop.id, format_duration(delay), delay)
            )
        end
        loop._self_paced_warn_source = "clamp"
    end
    loop.next_due_at = now + delay
    loop.next_wall_ms = nil
    loop._next_local = nil
    loop._next_jitter_ms = nil
    return "scheduled"
end

---@param kind "info"|"warn"|"error"
---@param message string
notify = function(kind, message)
    local ok, Notify = pcall(require, "pi.notify")
    if ok and type(Notify) == "table" and type(Notify[kind]) == "function" then
        pcall(Notify[kind], message)
        return
    end
    local levels = {
        info = vim.log.levels.INFO,
        warn = vim.log.levels.WARN,
        error = vim.log.levels.ERROR,
    }
    pcall(vim.notify, message, levels[kind] or vim.log.levels.INFO)
end

---@param value any
---@return boolean
is_finite_num = function(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---@return table?
local function get_cron()
    local ok, Cron = pcall(require, "pi.cron")
    if ok and type(Cron) == "table" and type(Cron.next_after) == "function" then
        return Cron
    end
    return nil
end

---@return table
local function cron_config()
    local cfg = loop_config().cron
    if type(cfg) == "table" then
        return cfg
    end
    return {}
end

---@return string|nil
local function config_default_tz()
    local value = cron_config().default_tz
    if type(value) ~= "string" then
        return nil
    end
    if value == "" or value == "local" then
        return nil
    end
    return value
end

---@return integer
local function cron_jitter_ms()
    local value = cron_config().jitter_ms
    if is_finite_num(value) and value >= 0 and value == math.floor(value) then
        return math.floor(value)
    end
    return 0
end

---@param provider any
---@return table|nil, string|nil
local function validate_tz_provider(provider)
    if type(provider) ~= "table" then
        return nil, "invalid timezone provider"
    end
    if type(provider.epoch_to_local) ~= "function" then
        return nil, "timezone provider missing epoch_to_local"
    end
    if type(provider.local_to_epochs) ~= "function" then
        return nil, "timezone provider missing local_to_epochs"
    end
    return provider, nil
end

---@param zone string|nil
---@return table|nil, string|nil
local function get_tz_provider(zone)
    if tz_provider_override.fn then
        local ok, provider, err = pcall(tz_provider_override.fn, zone)
        if not ok then
            return nil, "timezone provider failed: " .. tostring(provider)
        end
        if provider == nil then
            return nil, err or "timezone provider unavailable"
        end
        local valid, verify_err = validate_tz_provider(provider)
        if not valid then
            return nil, verify_err
        end
        return valid, nil
    end
    local ok, tz = pcall(require, "pi.tz")
    if not ok or type(tz) ~= "table" or type(tz.get) ~= "function" then
        return nil, "failed to load pi.tz"
    end
    local ok_get, provider, err = pcall(tz.get, zone)
    if not ok_get then
        return nil, "pi.tz.get failed: " .. tostring(provider)
    end
    if provider == nil then
        return nil, err or ("invalid timezone " .. tostring(zone))
    end
    local valid, verify_err = validate_tz_provider(provider)
    if not valid then
        return nil, verify_err
    end
    return valid, nil
end

---@param dt any
---@return table|nil, string|nil
local function normalize_local_fields(dt)
    if type(dt) ~= "table" then
        return nil, "timezone provider epoch_to_local returned invalid local date"
    end
    local keys = { "year", "month", "day", "hour", "min", "sec" }
    local fields = {}
    for _, key in ipairs(keys) do
        local value = dt[key]
        if not is_finite_num(value) then
            return nil, "timezone provider epoch_to_local returned incomplete local date"
        end
        fields[key] = math.floor(value)
    end
    return fields, nil
end

---@param max integer
---@return integer
local function roll_jitter(max)
    if max <= 0 then
        return 0
    end
    local value = nil
    if random_override.fn then
        local ok, result = pcall(random_override.fn, max)
        if ok and is_finite_num(result) then
            value = result
        end
    else
        local ok, result = pcall(math.random, 0, max)
        if ok and is_finite_num(result) then
            value = result
        end
    end
    if value == nil then
        return 0
    end
    value = math.floor(value)
    if value < 0 then
        return 0
    end
    if value > max then
        return max
    end
    return value
end

---@param cron string
---@param provider table
---@param after_wall_ms integer
---@return integer|nil target_wall_ms
---@return table|nil local_fields
---@return integer|nil jitter_ms
---@return string|nil err
local function compute_cron_wall(cron, provider, after_wall_ms)
    local Cron = get_cron()
    if not Cron then
        return nil, nil, nil, "pi.cron unavailable"
    end
    local base_ms, err = Cron.next_after(cron, after_wall_ms, provider)
    if not base_ms then
        return nil, nil, nil, err or "failed to compute cron occurrence"
    end
    local jitter = roll_jitter(cron_jitter_ms())
    local ok, dt = pcall(provider.epoch_to_local, math.floor(base_ms / 1000))
    if not ok then
        return nil, nil, nil, "timezone provider epoch_to_local failed: " .. tostring(dt)
    end
    local fields, fields_err = normalize_local_fields(dt)
    if not fields then
        return nil, nil, nil, fields_err
    end
    return math.floor(base_ms) + jitter, fields, jitter, nil
end

---@param loop pi.LoopInternal
---@param clear_due boolean|nil
local function clear_loop_schedule_fields(loop, clear_due)
    if clear_due then
        loop.next_due_at = nil
    end
    loop.next_wall_ms = nil
    loop._next_local = nil
    loop._next_jitter_ms = nil
end

---@param state pi.LoopSessionState
---@param loop pi.LoopInternal
---@param reason string
local function pause_loop_schedule_error(state, loop, reason)
    loop.state = "paused"
    loop.paused_reason = reason
    clear_loop_schedule_fields(loop, true)
    loop.pending_extra = false
    loop.pending_extra_at = nil
    state.dirty = true
    notify("error", "Loop " .. loop.id .. " paused: " .. reason)
end

---@param state pi.LoopSessionState
---@param loop pi.LoopInternal
---@param now integer
---@return boolean
local function schedule_cron_after(state, loop, now)
    local wall = wall_now_ms()
    local provider, provider_err = get_tz_provider(loop.tz)
    if not provider then
        pause_loop_schedule_error(state, loop, "failed to resolve timezone: " .. tostring(provider_err))
        return false
    end
    local target, fields, jitter, err = compute_cron_wall(loop.cron, provider, wall)
    if not target then
        pause_loop_schedule_error(state, loop, "failed to compute next cron occurrence: " .. tostring(err))
        return false
    end
    loop.next_wall_ms = target
    loop._next_local = fields
    loop._next_jitter_ms = jitter
    local due = now + (target - wall)
    if due <= now then
        due = now + 1
    end
    loop.next_due_at = due
    return true
end

---@param state pi.LoopSessionState
---@param loop pi.LoopInternal
---@param now integer
---@return boolean
local function schedule_waiting_after_round(state, loop, now)
    if loop.cron ~= nil then
        return schedule_cron_after(state, loop, now)
    end
    loop.next_due_at = now + loop.interval_ms
    loop.next_wall_ms = nil
    loop._next_local = nil
    loop._next_jitter_ms = nil
    return true
end

---@param state pi.LoopSessionState
---@param loop pi.LoopInternal
---@param preserve_due integer|nil
---@param preserve_wall integer|nil
---@param now integer
local function restore_extra_schedule(state, loop, preserve_due, preserve_wall, now)
    if preserve_due ~= nil then
        loop.next_due_at = preserve_due
        loop.next_wall_ms = preserve_wall
        return
    end
    if loop.cron ~= nil then
        schedule_waiting_after_round(state, loop, now)
        return
    end
    loop.next_due_at = now + loop.interval_ms
    loop.next_wall_ms = nil
    loop._next_local = nil
    loop._next_jitter_ms = nil
end

---@param loop any
---@return "literal"|"project"|"user"|"builtin"
local function prompt_source_of(loop)
    if type(loop) ~= "table" then
        return "literal"
    end
    local source = loop.prompt_source
    if source == "project" then
        return "project"
    end
    if source == "user" then
        return "user"
    end
    if source == "builtin" then
        return "builtin"
    end
    return "literal"
end

---@param loop pi.LoopInternal
---@return pi.Loop
local function snapshot(loop)
    local result = {
        id = loop.id,
        title = loop_title(loop),
        title_source = type(loop.title_source) == "string" and loop.title_source ~= "" and loop.title_source or nil,
        prompt = loop.prompt,
        prompt_source = prompt_source_of(loop),
        created_at = loop.created_at,
        expires_at = loop.expires_at,
        max_iterations = loop.max_iterations,
        iterations = loop.iterations,
        state = loop.state,
        next_due_at = loop.next_due_at,
        paused_reason = loop.paused_reason,
        last_started_at = loop.last_started_at,
        last_settled_at = loop.last_settled_at,
        consecutive_failures = loop.consecutive_failures,
        until_marker = loop.until_marker,
        pace = loop.pace or "fixed",
        self_paced = loop.pace == "auto",
        context = loop.context == "fresh" and "fresh" or "reuse",
    }
    if type(loop.round_session_id) == "string" and loop.round_session_id ~= "" then
        result.round_session_id = loop.round_session_id
    end
    if type(loop.round_session_file) == "string" and loop.round_session_file ~= "" then
        result.round_session_file = loop.round_session_file
    end
    if type(loop.round_status) == "string" and loop.round_status ~= "" then
        result.round_status = loop.round_status
    end
    if loop.last_delay_ms ~= nil then
        result.last_delay_ms = loop.last_delay_ms
    end
    if type(loop.last_delay_reason) == "string" and loop.last_delay_reason ~= "" then
        result.last_delay_reason = loop.last_delay_reason
    end
    if loop.last_paced_at ~= nil then
        result.last_paced_at = loop.last_paced_at
    end
    if type(loop.last_delay_source) == "string" and loop.last_delay_source ~= "" then
        result.last_delay_source = loop.last_delay_source
    end
    if loop.cron ~= nil then
        result.cron = loop.cron
        if type(loop.tz) == "string" and loop.tz ~= "" then
            result.tz = loop.tz
        end
    else
        result.interval_ms = loop.interval_ms
    end
    if loop.next_wall_ms ~= nil then
        result.next_wall_ms = loop.next_wall_ms
    end
    if type(loop.prompt_path) == "string" and loop.prompt_path ~= "" then
        result.prompt_path = loop.prompt_path
    end
    if loop.prompt_truncated == true then
        result.prompt_truncated = true
    end
    if type(loop.workspace) == "string" and loop.workspace ~= "" then
        result.workspace = loop.workspace
    end
    return result
end

---@param session pi.Session
---@return pi.LoopSessionState?
local function get_state(session)
    return sessions[session]
end

---@param session pi.Session
---@return pi.LoopSessionState
local function create_state(session)
    local state = {
        session = session,
        loops = {},
        next_seq = 0,
        next_token = 0,
        timer = nil,
        active_run = nil,
        running_loop_id = nil,
        dirty = false,
        processing = false,
        process_pending = false,
        epoch = 0,
    }
    sessions[session] = state
    return state
end

---@param state pi.LoopSessionState
---@param loop pi.LoopInternal
local function remove_loop_internal(state, loop)
    clear_loop_schedule_fields(loop, false)
    if state.loops[loop.id] == loop then
        state.loops[loop.id] = nil
        state.dirty = true
    end
    if state.running_loop_id == loop.id then
        local ar = state.active_run
        if not (ar and ar.loop_id == loop.id) then
            state.running_loop_id = nil
        end
    end
end

--- Close a fresh loop with a recorded reason before dropping it from memory.
--- Every removal path that used to just drop a loop goes through here, so the
--- ledger always explains why a loop ended (never a silent disappearance).
---@param state pi.LoopSessionState
---@param session pi.Session?
---@param loop pi.LoopInternal
---@param reason "max_iterations"|"until_met"|"expired"|"stopped"|"failed"|"finished"|"self_paced"
local function close_loop(state, session, loop, reason)
    if type(loop) == "table" and loop.context == "fresh" then
        history_record(session, state, "record_loop_closed", {
            loop_id = loop.id,
            closed_at = wall_now_ms(),
            close_reason = reason,
            state = "closed",
            title = loop_title(loop),
        })
    end
    remove_loop_internal(state, loop)
end

---@param state pi.LoopSessionState
---@param id string|nil
---@return pi.LoopInternal|nil, string|nil
local function resolve_loop(state, id)
    if not state or next(state.loops) == nil then
        return nil, "no loops"
    end
    if id == nil then
        local count, only = 0, nil
        for _, loop in pairs(state.loops) do
            count = count + 1
            only = loop
            if count > 1 then
                break
            end
        end
        if count == 0 then
            return nil, "no loops"
        end
        if count > 1 then
            return nil, "multiple loops; specify an id"
        end
        return only, nil
    end
    if type(id) ~= "string" or id == "" then
        return nil, "invalid loop id"
    end
    local exact = state.loops[id]
    if exact then
        return exact, nil
    end
    ---@type pi.LoopInternal[]
    local matches = {}
    for loop_id, loop in pairs(state.loops) do
        if loop_id:sub(1, #id) == id then
            matches[#matches + 1] = loop
        end
    end
    if #matches == 1 then
        return matches[1], nil
    end
    if #matches > 1 then
        return nil, "ambiguous loop id '" .. id .. "'"
    end
    return nil, "no loop with id '" .. id .. "'"
end

---@param session pi.Session
---@param id? string
---@return pi.LoopInternal|nil, pi.LoopSessionState|nil, string|nil
local function resolve_with_state(session, id)
    local state = get_state(session)
    if not state then
        return nil, nil, "no loops"
    end
    local loop, err = resolve_loop(state, id)
    if not loop then
        return nil, state, err
    end
    return loop, state, nil
end

---@param state pi.LoopSessionState
---@return pi.LoopInternal[]
local function sorted_loops(state)
    local arr = {}
    for _, loop in pairs(state.loops) do
        arr[#arr + 1] = loop
    end
    table.sort(arr, function(a, b)
        local rank_a = a.state == "running" and 1 or (a.state == "waiting" and 2 or 3)
        local rank_b = b.state == "running" and 1 or (b.state == "waiting" and 2 or 3)
        if rank_a ~= rank_b then
            return rank_a < rank_b
        end
        if a.state == "waiting" then
            local due_a = a.next_due_at or math.huge
            local due_b = b.next_due_at or math.huge
            if due_a ~= due_b then
                return due_a < due_b
            end
        end
        return a._seq < b._seq
    end)
    return arr
end

---@param token string
---@return boolean
local function looks_duration_token(token)
    if type(token) ~= "string" then
        return false
    end
    if token:match("^[%-+]?%d+%.?%d*[%a]$") then
        return true
    end
    if token:match("^[%-+]?%.%d+[%a]$") then
        return true
    end
    return false
end

---@param token string
---@return integer|nil, string|nil
local function parse_duration_token(token)
    if type(token) ~= "string" then
        return nil, "invalid duration"
    end
    local text = vim.trim(token)
    if text == "" then
        return nil, "invalid duration"
    end
    if text:sub(1, 1) == "-" or text:sub(1, 1) == "+" then
        return nil, "duration must be positive"
    end
    local unit = text:sub(-1)
    local factor = UNIT_MS[unit]
    if not factor then
        return nil, "invalid duration unit (use s/m/h/d)"
    end
    local number_text = text:sub(1, -2)
    if not (number_text:match("^%d+%.?%d*$") or number_text:match("^%.%d+$")) then
        return nil, "invalid duration '" .. text .. "'"
    end
    local value = tonumber(number_text)
    if not value or value ~= value or value <= 0 or value == math.huge then
        return nil, "duration must be positive"
    end
    local ms = math.floor(value * factor + 0.5)
    if ms < 1 then
        return nil, "duration is too small"
    end
    return ms, nil
end

---@param prompt any
---@return string|nil
local function validate_prompt(prompt)
    if type(prompt) ~= "string" then
        return "prompt is required"
    end
    local trimmed = vim.trim(prompt)
    if trimmed == "" then
        return "prompt is required"
    end
    local first = trimmed:match("^(%S+)")
    if first and LOCAL_COMMANDS[first] then
        return "prompt cannot start with local command '" .. first .. "'"
    end
    return nil
end

--- Resolve the default loop prompt lazily, never throwing into the scheduler.
---@param cwd string|nil
---@return { text: string, source: "project"|"user"|"builtin", path?: string, truncated?: boolean }|nil, string|nil
local function resolve_default_prompt(cwd)
    local ok_mod, LoopPrompt = pcall(require, "pi.loop_prompt")
    if not ok_mod or type(LoopPrompt) ~= "table" or type(LoopPrompt.resolve) ~= "function" then
        return nil, "loop prompt resolver unavailable"
    end
    local ok_resolve, result = pcall(LoopPrompt.resolve, cwd, validate_prompt)
    if not ok_resolve then
        return nil, "loop prompt resolution failed: " .. tostring(result)
    end
    if type(result) ~= "table" or type(result.text) ~= "string" or vim.trim(result.text) == "" then
        return nil, "loop prompt resolution returned no prompt"
    end
    local source = result.source
    if source ~= "project" and source ~= "user" and source ~= "builtin" then
        return nil, "loop prompt resolution returned an invalid source"
    end
    local path = nil
    if type(result.path) == "string" and result.path ~= "" then
        path = result.path
    end
    return {
        text = result.text,
        source = source,
        path = path,
        truncated = result.truncated == true or nil,
    }
end

---@param value any
---@param label string
---@return integer|nil, string|nil
local function validate_positive_ms(value, label)
    if type(value) ~= "number" or value ~= value or value <= 0 or value == math.huge then
        return nil, label .. " must be a positive number of milliseconds"
    end
    local ms = math.floor(value)
    if ms < 1 then
        return nil, label .. " is too small"
    end
    return ms, nil
end

---@param value any
---@return integer|nil, string|nil
local function validate_max_iterations(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value ~= math.floor(value) then
        return nil, "max_iterations must be a positive integer"
    end
    if value <= 0 then
        return nil, "max_iterations must be a positive integer"
    end
    return math.floor(value), nil
end

---@param session any
---@return boolean
local function is_idle(session)
    if session == nil then
        return false
    end
    local rpc = session.rpc
    if not rpc or type(rpc.is_running) ~= "function" then
        return false
    end
    local ok, running = pcall(rpc.is_running, rpc)
    if not ok or not running then
        return false
    end
    local Manager = package.loaded["pi.sessions.manager"]
    if type(Manager) == "table" and type(Manager.is_run_in_flight) == "function" then
        local probe_ok, active = pcall(Manager.is_run_in_flight, session)
        if probe_ok then
            return not active
        end
    end
    if session._detached_busy or session._detached_compacting or session._detached_retrying then
        return false
    end
    local chat = session.chat
    if chat then
        local probes = { "is_streaming", "is_compacting", "is_retrying" }
        for _, name in ipairs(probes) do
            if type(chat[name]) == "function" then
                local probe_ok, busy = pcall(chat[name], chat)
                if not probe_ok or busy then
                    return false
                end
            end
        end
    end
    return true
end

--- Whether the loaded goal module reports an active goal for `session`.
--- Only inspects `package.loaded`: the loop scheduler must never force-load
--- the goal module on a startup or idle path.
---@param session any
---@return boolean
local function goal_is_active(session)
    local Goal = package.loaded["pi.goal"]
    if type(Goal) ~= "table" or type(Goal.is_active) ~= "function" then
        return false
    end
    local ok, active = pcall(Goal.is_active, session)
    return ok and active == true
end

--- Ask the bundled title extension to name this session from a loop prompt.
---
--- Why: under `context=fresh` every round runs in a child session, so the
--- parent never completes a turn and `extensions/title.ts`'s usual triggers
--- (`turn_end` / `agent_settled`) never fire — :PiSessions would show `(unnamed)`
--- for the entire loop. The request is a normal `prompt` RPC whose private
--- prefix the extension's `input` handler always consumes (`handled`): it
--- creates no user message and no agent run, and it names the session only when
--- that session still has no name.
---
--- Best effort by design: a session without a live RPC, a disabled title config
--- or a failed channel write leaves the name alone. A title is cosmetic, so
--- nothing here may raise or notify — there is no user action to react to.
---@param session pi.Session
---@param prompt string|nil
---@return boolean sent
local function request_loop_title(session, prompt)
    if type(prompt) ~= "string" or prompt == "" then
        return false
    end
    -- Always send the private trigger: the bundled title extension consumes it
    -- (never a user message), writes the deterministic fallback name even when
    -- AI titles are disabled, and still attempts AI naming when enabled.
    local rpc = session and session.rpc
    if type(rpc) ~= "table" or type(rpc.send) ~= "function" or type(rpc.is_running) ~= "function" then
        return false
    end
    local ok_running, running = pcall(rpc.is_running, rpc)
    if not ok_running or not running then
        return false
    end
    local state = get_state(session)
    if not is_idle(session) then
        if state and not state._invalid then
            state.pending_title_prompt = prompt
        end
        return false
    end
    if state and not state._invalid then
        state.pending_title_prompt = nil
    end
    local ok_send, sent = pcall(rpc.send, rpc, { type = "prompt", message = TITLE_TRIGGER_PREFIX .. prompt })
    return ok_send and sent ~= false
end

--- Send a deferred loop-title request once the parent session is idle again.
---@param session pi.Session
local function flush_pending_loop_title(session)
    local state = get_state(session)
    if not state or state._invalid then
        return
    end
    local prompt = state.pending_title_prompt
    if type(prompt) ~= "string" or prompt == "" or not is_idle(session) then
        return
    end
    state.pending_title_prompt = nil
    request_loop_title(session, prompt)
end

---@param state pi.LoopSessionState
---@return boolean
local function has_active_loops(state)
    for _, loop in pairs(state.loops) do
        if loop.state == "waiting" or loop.state == "running" then
            return true
        end
    end
    return false
end

---@param state pi.LoopSessionState
local function stop_and_close_timer(state)
    local timer = state.timer
    if not timer then
        return
    end
    state.timer = nil
    pcall(timer.stop, timer)
    local ok, closing = pcall(timer.is_closing, timer)
    if not ok or not closing then
        pcall(timer.close, timer)
    end
end

-- ---------------------------------------------------------------------------
-- Persistence helpers (lazy `pi.loop_store` access; never required at load)
-- ---------------------------------------------------------------------------

---@return table?
local function get_store()
    local ok, Store = pcall(require, "pi.loop_store")
    if ok and type(Store) == "table" then
        return Store
    end
    return nil
end

---@param Store table?
local function mark_persist_activity(Store)
    if sweep_started then
        return
    end
    sweep_started = true
    if Store and type(Store.schedule_sweep) == "function" then
        pcall(Store.schedule_sweep)
    end
end

---@param key string
---@param message string
local function warn_persist_once(key, message)
    if persist_warned[key] then
        return
    end
    persist_warned[key] = true
    notify("warn", message)
end

---@param keys table<string, boolean>
---@param values string|string[]|nil
local function add_persist_keys(keys, values)
    if type(values) == "string" and values ~= "" then
        keys[values] = true
    elseif type(values) == "table" then
        for _, value in pairs(values) do
            if type(value) == "string" and value ~= "" then
                keys[value] = true
            end
        end
    end
end

---@param keys table<string, boolean>
---@return string[]
local function sorted_persist_keys(keys)
    local list = {}
    for key in pairs(keys) do
        list[#list + 1] = key
    end
    table.sort(list)
    return list
end

---@param Store table
---@param session any
---@param extra string|string[]|nil
---@return table<string, boolean>
local function collect_persist_keys(Store, session, extra)
    local keys = {}
    add_persist_keys(keys, extra)
    if session ~= nil and type(Store.keys_for_session) == "function" then
        local session_keys = Store.keys_for_session(session)
        if type(session_keys) == "table" then
            if type(session_keys.file) == "string" and session_keys.file ~= "" then
                keys[session_keys.file] = true
            end
            if type(session_keys.fallback) == "string" and session_keys.fallback ~= "" then
                keys[session_keys.fallback] = true
            end
        end
    end
    return keys
end

---@param session pi.Session|nil
---@param state pi.LoopSessionState|nil
---@param old_keys string|string[]|nil
---@return boolean
local function delete_persisted(session, state, old_keys)
    local ok_call, result = pcall(function()
        local Store = get_store()
        if not Store then
            return false
        end
        if type(Store.enabled) ~= "function" or not Store.enabled() then
            return false
        end
        local keys = collect_persist_keys(Store, session, old_keys)
        if state and type(state.owner_key) == "string" and state.owner_key ~= "" then
            keys[state.owner_key] = true
        end
        if next(keys) == nil then
            return false
        end
        mark_persist_activity(Store)
        local all_ok = true
        for _, key in ipairs(sorted_persist_keys(keys)) do
            if type(Store.delete) == "function" then
                local call_ok, deleted = pcall(Store.delete, key)
                if not call_ok or deleted == false then
                    all_ok = false
                end
            else
                all_ok = false
            end
        end
        return all_ok
    end)
    if state then
        state.owner_key = nil
    end
    if not ok_call then
        warn_persist_once("delete", "pi.loop: persistence delete failed: " .. tostring(result))
        return false
    end
    return result == true
end

---@param Store table
---@param state pi.LoopSessionState
---@param session pi.Session
---@param m0 integer
---@param w0 integer
---@return table
local function build_persist_record(Store, state, session, m0, w0)
    ---@param t integer|nil
    ---@return integer|nil
    local function to_wall(t)
        if t == nil then
            return nil
        end
        return Store.mono_to_wall(t, m0, w0)
    end
    local loops = {}
    for id, loop in pairs(state.loops) do
        local is_cron = loop.cron ~= nil
        local item = {
            id = loop.id,
            prompt = loop.prompt,
            prompt_source = prompt_source_of(loop),
            created_at = to_wall(loop.created_at),
            expires_at = to_wall(loop.expires_at),
            iterations = loop.iterations,
            consecutive_failures = loop.consecutive_failures or 0,
            pace = loop.pace == "auto" and "auto" or "fixed",
            context = loop.context == "fresh" and "fresh" or "reuse",
        }
        if type(loop.round_session_id) == "string" and loop.round_session_id ~= "" then
            item.round_session_id = loop.round_session_id
        end
        if type(loop.round_session_file) == "string" and loop.round_session_file ~= "" then
            item.round_session_file = loop.round_session_file
        end
        if type(loop.round_status) == "string" and loop.round_status ~= "" then
            item.round_status = loop.round_status
        end
        if type(loop.title) == "string" and loop.title ~= "" then
            item.title = loop.title
            item.title_source = type(loop.title_source) == "string" and loop.title_source or "prompt"
        end
        if is_cron then
            item.cron = loop.cron
            if type(loop.tz) == "string" and loop.tz ~= "" then
                item.tz = loop.tz
            end
        else
            item.interval_ms = loop.interval_ms
        end
        if loop.last_delay_ms ~= nil then
            item.last_delay_ms = loop.last_delay_ms
        end
        if type(loop.last_delay_reason) == "string" and loop.last_delay_reason ~= "" then
            item.last_delay_reason = loop.last_delay_reason
        end
        if loop.last_paced_at ~= nil then
            item.last_paced_at = to_wall(loop.last_paced_at)
        end
        if type(loop.last_delay_source) == "string" and loop.last_delay_source ~= "" then
            item.last_delay_source = loop.last_delay_source
        end
        if type(loop.prompt_path) == "string" and loop.prompt_path ~= "" then
            item.prompt_path = loop.prompt_path
        end
        if loop.prompt_truncated == true then
            item.prompt_truncated = true
        end
        if type(loop.workspace) == "string" and loop.workspace ~= "" then
            item.workspace = loop.workspace
        end
        if loop.max_iterations ~= nil then
            item.max_iterations = loop.max_iterations
        end
        local saved_state = loop.state
        local saved_due = nil
        if saved_state == "running" then
            saved_state = "waiting"
            if not is_cron then
                if loop.next_due_at ~= nil then
                    saved_due = loop.next_due_at
                else
                    saved_due = m0
                end
            end
        elseif saved_state == "waiting" then
            if not is_cron then
                saved_due = loop.next_due_at
                if loop.pending_extra then
                    local extra_due = loop.pending_extra_at or m0
                    if saved_due == nil or extra_due < saved_due then
                        saved_due = extra_due
                    end
                end
            end
        elseif saved_state == "paused" then
            saved_state = "paused"
            saved_due = nil
            if type(loop.paused_reason) == "string" and loop.paused_reason ~= "" then
                item.paused_reason = loop.paused_reason
            end
        else
            saved_state = "waiting"
        end
        item.state = saved_state
        if is_cron then
            if saved_state ~= "paused" and loop.state ~= "paused" and loop.next_wall_ms ~= nil then
                item.next_wall_ms = loop.next_wall_ms
                local next_local = normalize_local_fields(loop._next_local)
                if next_local then
                    item.next_local = next_local
                end
                local jitter = loop._next_jitter_ms
                if
                    type(jitter) == "number"
                    and is_finite_num(jitter)
                    and jitter >= 0
                    and jitter == math.floor(jitter)
                then
                    item.next_jitter_ms = math.floor(jitter)
                end
            end
        elseif saved_due ~= nil then
            item.next_due_at = to_wall(saved_due)
        end
        if loop.last_started_at ~= nil then
            item.last_started_at = to_wall(loop.last_started_at)
        end
        if loop.last_settled_at ~= nil then
            item.last_settled_at = to_wall(loop.last_settled_at)
        end
        if type(loop.until_marker) == "string" and loop.until_marker ~= "" then
            item.until_marker = loop.until_marker
        end
        loops[id] = item
    end
    local record = {
        version = Store.VERSION or 1,
        saved_at = w0,
        loops = loops,
    }
    if type(session.session_file) == "string" and session.session_file ~= "" then
        record.session_file = session.session_file
    end
    if type(session.id) == "string" and session.id ~= "" then
        record.session_id = session.id
    end
    if type(session.cwd) == "string" and session.cwd ~= "" then
        record.cwd = session.cwd
    end
    return record
end

---@param state pi.LoopSessionState
---@param session pi.Session
---@return boolean
local function save_persisted_impl(state, session)
    local Store = get_store()
    if not Store then
        return false
    end
    if type(Store.enabled) ~= "function" or not Store.enabled() then
        return false
    end
    if next(state.loops) == nil then
        return false
    end
    if type(Store.mono_to_wall) ~= "function" or type(Store.write) ~= "function" then
        return false
    end
    local current_key = nil
    if type(Store.key_for_session) == "function" then
        current_key = Store.key_for_session(session)
    end
    local key = current_key
    if type(key) ~= "string" or key == "" then
        key = state.owner_key
    end
    if type(key) ~= "string" or key == "" then
        return false
    end
    local m0 = current_ms()
    local w0 = wall_now_ms()
    local record = build_persist_record(Store, state, session, m0, w0)
    mark_persist_activity(Store)
    local ok_write = Store.write(key, record)
    if not ok_write then
        return false
    end
    local previous_owner = state.owner_key
    state.owner_key = key
    flush_pending_history(session, state)
    if
        type(current_key) == "string"
        and current_key ~= ""
        and type(previous_owner) == "string"
        and previous_owner ~= ""
        and current_key ~= previous_owner
    then
        if type(Store.delete) == "function" then
            pcall(Store.delete, previous_owner)
        end
    end
    return true
end

---@param state pi.LoopSessionState
---@param session pi.Session
---@return boolean
local function save_persisted(state, session)
    if not state or state._invalid then
        return false
    end
    local ok_call, result = pcall(save_persisted_impl, state, session)
    if not ok_call then
        warn_persist_once("save", "pi.loop: persistence save failed: " .. tostring(result))
        return false
    end
    return result == true
end

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---@param value any
---@return integer|nil
local function validate_nonneg_integer(value)
    if not is_finite_number(value) or value < 0 or value ~= math.floor(value) then
        return nil
    end
    return math.floor(value)
end

---@param Store table
---@param wall_t any
---@param m1 integer
---@param w1 integer
---@return integer|nil
local function restore_wall_to_mono(Store, wall_t, m1, w1)
    if not is_finite_number(wall_t) or type(Store.wall_to_mono) ~= "function" then
        return nil
    end
    local ok, value = pcall(Store.wall_to_mono, wall_t, m1, w1)
    if ok and is_finite_number(value) then
        return math.floor(value)
    end
    return nil
end

---@param raw_local any
---@return table|nil
local function decode_next_local_fields(raw_local)
    if type(raw_local) ~= "table" then
        return nil
    end
    for _, key in ipairs({ "year", "month", "day", "hour", "min", "sec" }) do
        local value = raw_local[key]
        if not is_finite_number(value) or value ~= math.floor(value) then
            return nil
        end
    end
    local fields = normalize_local_fields(raw_local)
    if not fields then
        return nil
    end
    if
        fields.month < 1
        or fields.month > 12
        or fields.day < 1
        or fields.day > 31
        or fields.hour < 0
        or fields.hour > 23
        or fields.min < 0
        or fields.min > 59
        or fields.sec < 0
        or fields.sec > 59
    then
        return nil
    end
    return fields
end

---@param Store table
---@param id any
---@param raw any
---@param m1 integer
---@param w1 integer
---@return pi.LoopInternal|nil
local function decode_persisted_loop(Store, id, raw, m1, w1)
    if type(id) ~= "string" or #id ~= 8 or not id:match("^[0-9a-f]+$") then
        return nil
    end
    if type(raw) ~= "table" then
        return nil
    end
    if raw.id ~= id then
        return nil
    end
    if type(raw.prompt) ~= "string" then
        return nil
    end
    if validate_prompt(raw.prompt) then
        return nil
    end
    local prompt_source = prompt_source_of(raw)
    local prompt_path = nil
    if raw.prompt_path ~= nil then
        if type(raw.prompt_path) ~= "string" then
            return nil
        end
        if raw.prompt_path ~= "" then
            prompt_path = raw.prompt_path
        end
    end
    local prompt_truncated = raw.prompt_truncated == true or nil
    local pace = "fixed"
    if raw.pace ~= nil then
        if raw.pace ~= "fixed" and raw.pace ~= "auto" then
            return nil
        end
        pace = raw.pace
    end
    local context = "reuse"
    if raw.context ~= nil then
        if raw.context ~= "reuse" and raw.context ~= "fresh" then
            return nil
        end
        context = raw.context
    end
    local round_session_id = nil
    if raw.round_session_id ~= nil then
        if type(raw.round_session_id) ~= "string" or raw.round_session_id == "" then
            return nil
        end
        round_session_id = raw.round_session_id
    end
    local round_session_file = nil
    if raw.round_session_file ~= nil then
        if type(raw.round_session_file) ~= "string" or raw.round_session_file == "" then
            return nil
        end
        round_session_file = raw.round_session_file
    end
    local workspace = nil
    if raw.workspace ~= nil then
        if type(raw.workspace) ~= "string" then
            return nil
        end
        if raw.workspace ~= "" then
            workspace = raw.workspace
        end
    end
    local round_status = nil
    if raw.round_status ~= nil then
        local status = raw.round_status
        if
            status ~= "running"
            and status ~= "completed"
            and status ~= "failed"
            and status ~= "aborted"
            and status ~= "interrupted"
        then
            return nil
        end
        if status == "running" then
            status = "interrupted"
        end
        round_status = status
    end
    local is_cron = raw.cron ~= nil
    if pace == "auto" and (is_cron or raw.at ~= nil) then
        return nil
    end
    local interval_ms = nil
    local cron_expr = nil
    local cron_tz = nil
    local cron_provider = nil
    if is_cron then
        if raw.interval_ms ~= nil then
            return nil
        end
        local Cron = get_cron()
        if not Cron or type(Cron.normalize) ~= "function" then
            return nil
        end
        local canonical = Cron.normalize(raw.cron)
        if not canonical then
            return nil
        end
        cron_expr = canonical
        if raw.tz ~= nil then
            if type(raw.tz) ~= "string" then
                return nil
            end
            if raw.tz ~= "" and raw.tz ~= "local" then
                local provider = get_tz_provider(raw.tz)
                if not provider then
                    return nil
                end
                cron_tz = raw.tz
                cron_provider = provider
            end
        end
    else
        local validated, interval_err = validate_positive_ms(raw.interval_ms, "interval_ms")
        if interval_err or validated == nil then
            return nil
        end
        interval_ms = validated
        if interval_ms < MIN_INTERVAL_MS then
            interval_ms = MIN_INTERVAL_MS
        end
    end
    if not is_finite_number(raw.created_at) or not is_finite_number(raw.expires_at) then
        return nil
    end
    local ttl = raw.expires_at - raw.created_at
    if ttl <= 0 or ttl > MAX_TTL_MS then
        return nil
    end
    local created_at = restore_wall_to_mono(Store, raw.created_at, m1, w1)
    local expires_at = restore_wall_to_mono(Store, raw.expires_at, m1, w1)
    if created_at == nil or expires_at == nil then
        return nil
    end
    if expires_at <= m1 then
        return nil
    end
    if expires_at - m1 > MAX_TTL_MS then
        expires_at = m1 + MAX_TTL_MS
    end
    local iterations = validate_nonneg_integer(raw.iterations)
    if iterations == nil then
        return nil
    end
    local max_iterations = nil
    if raw.max_iterations ~= nil then
        local max_val, max_err = validate_max_iterations(raw.max_iterations)
        if max_err or max_val == nil then
            return nil
        end
        max_iterations = max_val
        if iterations >= max_iterations then
            return nil
        end
    end
    if raw.state ~= "waiting" and raw.state ~= "running" and raw.state ~= "paused" then
        return nil
    end
    local state = raw.state == "running" and "waiting" or raw.state
    local consecutive_failures = 0
    if raw.consecutive_failures ~= nil then
        local failures = validate_nonneg_integer(raw.consecutive_failures)
        if failures == nil then
            return nil
        end
        consecutive_failures = failures
    end
    local until_marker = nil
    if raw.until_marker ~= nil then
        if type(raw.until_marker) ~= "string" or vim.trim(raw.until_marker) == "" then
            return nil
        end
        until_marker = raw.until_marker
    end
    local last_started_at = nil
    if raw.last_started_at ~= nil then
        last_started_at = restore_wall_to_mono(Store, raw.last_started_at, m1, w1)
    end
    local last_settled_at = nil
    if raw.last_settled_at ~= nil then
        last_settled_at = restore_wall_to_mono(Store, raw.last_settled_at, m1, w1)
    end
    local last_delay_ms = nil
    if raw.last_delay_ms ~= nil then
        if not is_positive_integer(raw.last_delay_ms) then
            return nil
        end
        last_delay_ms = math.floor(raw.last_delay_ms)
    end
    local last_delay_reason = nil
    if raw.last_delay_reason ~= nil then
        if type(raw.last_delay_reason) ~= "string" then
            return nil
        end
        if raw.last_delay_reason ~= "" then
            last_delay_reason = raw.last_delay_reason
        end
    end
    local last_paced_at = nil
    if raw.last_paced_at ~= nil then
        last_paced_at = restore_wall_to_mono(Store, raw.last_paced_at, m1, w1)
        if last_paced_at == nil then
            return nil
        end
    end
    local last_delay_source = nil
    if raw.last_delay_source ~= nil then
        local source = raw.last_delay_source
        if source ~= "marker" and source ~= "clamp" and source ~= "fallback" and source ~= "extra" then
            return nil
        end
        last_delay_source = source
    end
    local next_due_at = nil
    local paused_reason = nil
    local next_wall_ms = nil
    local next_local = nil
    local next_jitter_ms = nil
    local persisted_local = nil
    local persisted_jitter = nil
    if is_cron then
        if raw.next_local ~= nil then
            persisted_local = decode_next_local_fields(raw.next_local)
        end
        if
            is_finite_number(raw.next_jitter_ms)
            and raw.next_jitter_ms >= 0
            and raw.next_jitter_ms == math.floor(raw.next_jitter_ms)
        then
            persisted_jitter = math.floor(raw.next_jitter_ms)
        end
    end
    if state == "paused" then
        if type(raw.paused_reason) == "string" and raw.paused_reason ~= "" then
            paused_reason = raw.paused_reason
        end
    elseif is_cron then
        local provider = cron_provider or get_tz_provider(cron_tz)
        if not provider then
            return nil
        end
        local preserved = false
        if raw.state == "waiting" and is_finite_number(raw.next_wall_ms) and raw.next_wall_ms > w1 then
            local wall_target = math.floor(raw.next_wall_ms)
            local restored_local = persisted_local
            local restored_jitter = persisted_jitter
            if cron_tz == nil then
                -- Local timezone may have changed since the record was saved.
                -- Only trust persisted local fields; legacy records without
                -- them are remapped by revalidation using the current provider.
                if restored_local == nil then
                    restored_jitter = nil
                elseif restored_jitter == nil then
                    restored_jitter = 0
                end
            else
                if restored_local == nil then
                    local ok_local, dt = pcall(provider.epoch_to_local, math.floor(wall_target / 1000))
                    if not ok_local then
                        return nil
                    end
                    restored_local = normalize_local_fields(dt)
                    if not restored_local then
                        return nil
                    end
                end
                if restored_jitter == nil then
                    local residual = 0
                    local ok_epochs, epochs = pcall(
                        provider.local_to_epochs,
                        restored_local.year,
                        restored_local.month,
                        restored_local.day,
                        restored_local.hour,
                        restored_local.min,
                        restored_local.sec
                    )
                    if ok_epochs and type(epochs) == "table" and is_finite_number(epochs[1]) then
                        local base_ms = math.floor(epochs[1] * 1000)
                        if base_ms <= wall_target then
                            residual = wall_target - base_ms
                        end
                    end
                    restored_jitter = residual
                end
            end
            next_wall_ms = wall_target
            next_local = restored_local
            next_jitter_ms = restored_jitter
            local due = m1 + (wall_target - w1)
            if due <= m1 then
                due = m1 + 1
            end
            next_due_at = due
            preserved = true
        end
        if not preserved then
            local target, fields, jitter = compute_cron_wall(assert(cron_expr), provider, w1)
            if not target then
                return nil
            end
            next_wall_ms = target
            next_local = fields
            next_jitter_ms = jitter
            local due = m1 + (target - w1)
            if due <= m1 then
                due = m1 + 1
            end
            next_due_at = due
        end
    else
        local due = restore_wall_to_mono(Store, raw.next_due_at, m1, w1)
        if due == nil or due < m1 then
            due = m1
        end
        next_due_at = due
    end
    local loop = {
        id = id,
        title = type(raw.title) == "string" and vim.trim(raw.title) ~= "" and vim.trim(raw.title) or nil,
        title_source = (
            type(raw.title_source) == "string"
            and (raw.title_source == "prompt" or raw.title_source == "user" or raw.title_source == "auto")
        )
                and raw.title_source
            or nil,
        prompt = raw.prompt,
        prompt_source = prompt_source,
        prompt_path = prompt_path,
        prompt_truncated = prompt_truncated,
        workspace = workspace,
        interval_ms = interval_ms,
        pace = pace,
        context = context,
        round_session_id = round_session_id,
        round_session_file = round_session_file,
        round_status = round_status,
        created_at = created_at,
        expires_at = expires_at,
        max_iterations = max_iterations,
        iterations = iterations,
        state = state,
        next_due_at = next_due_at,
        paused_reason = paused_reason,
        last_started_at = last_started_at,
        last_settled_at = last_settled_at,
        last_delay_ms = last_delay_ms,
        last_delay_reason = last_delay_reason,
        last_paced_at = last_paced_at,
        last_delay_source = last_delay_source,
        consecutive_failures = consecutive_failures,
        until_marker = until_marker,
        _self_paced_warn_source = nil,
        _seq = 0,
        pending_extra = false,
        pending_extra_at = nil,
    }
    if is_cron then
        loop.cron = cron_expr
        loop.tz = cron_tz
        loop.next_wall_ms = next_wall_ms
        loop._next_local = next_local
        loop._next_jitter_ms = next_jitter_ms
    end
    return loop
end

---@param state pi.LoopSessionState
local function ensure_timer_policy(state)
    if not has_active_loops(state) then
        stop_and_close_timer(state)
        return
    end
    if not state.timer then
        local ok, timer = pcall(uv.new_timer)
        if not ok then
            notify("error", "Loop timer creation failed: " .. tostring(timer))
        elseif not timer then
            notify("error", "Loop timer creation failed: uv.new_timer returned nil")
        else
            state.timer = timer
        end
    end
end

--- Process one session from a timer callback, guarded against stale handles.
---@param state pi.LoopSessionState
---@param session pi.Session
---@param epoch integer
local function tick_state(state, session, epoch)
    if not state or state._invalid or sessions[session] ~= state or state.epoch ~= epoch then
        return
    end
    local now = current_ms()
    if process_session then
        process_session(state, session, now)
    end
    if commit then
        commit(state, session, now)
    end
end

---@param state pi.LoopSessionState
---@param now integer
arm_timer = function(state, now)
    if not state or state._invalid then
        return
    end
    state.epoch = (state.epoch or 0) + 1
    local epoch = state.epoch
    local session = state.session
    ensure_timer_policy(state)
    local timer = state.timer
    if not timer then
        return
    end
    pcall(timer.stop, timer)
    if state.active_run then
        return
    end
    local earliest = nil
    local earliest_kind = nil
    ---@param value integer|nil
    ---@param kind "due"|"expiry"
    local function consider(value, kind)
        if value == nil then
            return
        end
        if earliest == nil or value < earliest or (value == earliest and kind == "expiry") then
            earliest = value
            earliest_kind = kind
        end
    end
    for _, loop in pairs(state.loops) do
        local due = nil
        if loop.state == "waiting" then
            due = loop.next_due_at
            if loop.pending_extra then
                local extra_due = loop.pending_extra_at or now
                if due == nil or extra_due < due then
                    due = extra_due
                end
            end
        elseif loop.state == "paused" and loop.pending_extra then
            due = loop.pending_extra_at or now
        end
        consider(due, "due")
        if loop.state ~= "running" then
            consider(loop.expires_at, "expiry")
        end
    end
    if earliest == nil then
        return
    end
    local delay = earliest - now
    if delay <= 0 then
        if earliest_kind == "expiry" then
            delay = 1
        else
            delay = BUSY_FALLBACK_MS
        end
    end
    if delay < 1 then
        delay = 1
    end
    local ok, err = pcall(timer.start, timer, delay, 0, function()
        vim.schedule(function()
            tick_state(state, session, epoch)
        end)
    end)
    if not ok then
        notify("error", "Loop timer start failed: " .. tostring(err))
        stop_and_close_timer(state)
    end
end

commit = function(state, session, now)
    if not state or state._invalid then
        return
    end
    local dirty = state.dirty
    local loops_empty = next(state.loops) == nil
    if not state.active_run and loops_empty then
        if dirty or state.owner_key ~= nil then
            delete_persisted(session, state, nil)
        end
        state.dirty = false
        state._invalid = true
        state.epoch = (state.epoch or 0) + 1
        stop_and_close_timer(state)
        if sessions[session] == state then
            sessions[session] = nil
        end
        if dirty then
            M._sync_ui(session)
        end
        return
    end
    if loops_empty then
        if dirty or state.owner_key ~= nil then
            delete_persisted(session, state, nil)
        end
    elseif dirty then
        save_persisted(state, session)
    end
    arm_timer(state, now or current_ms())
    if dirty then
        state.dirty = false
        M._sync_ui(session)
    end
end

---@param loop pi.LoopInternal
---@param now integer
---@return boolean
local function can_run_more(loop, now)
    if now >= loop.expires_at then
        return false
    end
    if loop.max_iterations and loop.iterations >= loop.max_iterations then
        return false
    end
    return true
end

---@param state pi.LoopSessionState
---@param now integer
local function expire_loops(state, now)
    local entries = {}
    for id, loop in pairs(state.loops) do
        local active = state.active_run and state.active_run.loop_id == id
        if not active and loop.state ~= "running" then
            if now >= loop.expires_at then
                entries[#entries + 1] = { loop = loop, reason = "expired" }
            elseif loop.max_iterations and loop.iterations >= loop.max_iterations then
                entries[#entries + 1] = { loop = loop, reason = "max" }
            end
        end
    end
    table.sort(entries, function(a, b)
        return a.loop._seq < b.loop._seq
    end)
    for _, entry in ipairs(entries) do
        local loop = entry.loop
        if state.loops[loop.id] == loop then
            if entry.reason == "expired" then
                close_loop(state, state.session, loop, "expired")
                notify("warn", "Loop " .. loop.id .. " expired")
            else
                close_loop(state, state.session, loop, "max_iterations")
                notify("info", "Loop " .. loop.id .. " finished (max iterations reached)")
            end
        end
    end
end

---@param state pi.LoopSessionState
---@param now integer
---@return table[]
local function collect_due(state, now)
    local candidates = {}
    for _, loop in pairs(state.loops) do
        if loop.state ~= "running" then
            local due = nil
            if loop.state == "waiting" then
                due = loop.next_due_at
                if loop.pending_extra then
                    local extra_due = loop.pending_extra_at or now
                    if due == nil or extra_due < due then
                        due = extra_due
                    end
                end
            elseif loop.state == "paused" and loop.pending_extra then
                due = loop.pending_extra_at or now
            end
            if due ~= nil and due <= now then
                candidates[#candidates + 1] = { loop = loop, due = due }
            end
        end
    end
    table.sort(candidates, function(a, b)
        if a.due ~= b.due then
            return a.due < b.due
        end
        return a.loop._seq < b.loop._seq
    end)
    return candidates
end

---@param state pi.LoopSessionState
---@param session pi.Session
---@param loop pi.LoopInternal
---@param ar pi.LoopActiveRun|nil
---@param now integer
local function complete_success(state, session, loop, ar, now)
    local kind = ar and ar.kind or "scheduled"
    local preserve = ar and ar.preserve_due_at or nil
    local preserve_wall = ar and ar.preserve_wall_ms or nil
    local was_paused = ar and ar.was_paused or false
    local restore_reason = ar and ar.restore_paused_reason or nil
    state.active_run = nil
    state.running_loop_id = nil
    state.dirty = true
    loop.last_settled_at = now
    loop.consecutive_failures = 0
    loop.round_status = "completed"
    if loop.max_iterations and loop.iterations >= loop.max_iterations then
        close_loop(state, session, loop, "max_iterations")
        notify("info", "Loop " .. loop.id .. " finished (max iterations reached)")
        return
    end
    if now >= loop.expires_at then
        close_loop(state, session, loop, "expired")
        notify("warn", "Loop " .. loop.id .. " expired")
        return
    end
    local resumed_due = loop.state == "waiting" and loop.next_due_at ~= nil and loop.next_due_at <= now
    if was_paused then
        loop.state = "paused"
        loop.paused_reason = restore_reason or "paused by user"
        clear_loop_schedule_fields(loop, true)
    elseif loop.state == "paused" then
        loop.paused_reason = loop.paused_reason or "paused by user"
        clear_loop_schedule_fields(loop, true)
    elseif resumed_due then
        loop.state = "waiting"
        loop.paused_reason = nil
    else
        loop.state = "waiting"
        loop.paused_reason = nil
        if kind == "extra" then
            restore_extra_schedule(state, loop, preserve, preserve_wall, now)
        else
            schedule_waiting_after_round(state, loop, now)
        end
    end
end

---@param state pi.LoopSessionState
---@param session pi.Session
---@param loop pi.LoopInternal
---@param ar pi.LoopActiveRun
---@param info table
---@param now integer
local function finish_settled_run(state, session, loop, ar, info, now)
    local kind = ar.kind
    local preserve = ar.preserve_due_at
    local preserve_wall = ar.preserve_wall_ms
    local was_paused = ar.was_paused
    local restore_reason = ar.restore_paused_reason
    state.active_run = nil
    state.running_loop_id = nil
    state.dirty = true
    loop.last_settled_at = now
    local aborted = info.aborted == true
    local is_error = info.error == true
    if aborted then
        loop.round_status = "aborted"
    elseif is_error then
        loop.round_status = "failed"
    else
        loop.round_status = "completed"
    end
    if aborted then
        loop.consecutive_failures = 0
        loop.state = "paused"
        loop.paused_reason = "aborted by user"
        clear_loop_schedule_fields(loop, true)
        loop.pending_extra = false
        loop.pending_extra_at = nil
        notify("warn", "Loop " .. loop.id .. " paused: aborted by user")
        return
    end
    if is_error then
        loop.consecutive_failures = loop.consecutive_failures + 1
        local max_failures = max_consecutive_failures()
        local reason = "consecutive failures"
        if type(info.error_message) == "string" and info.error_message ~= "" then
            reason = info.error_message
        end
        if loop.consecutive_failures >= max_failures then
            loop.state = "paused"
            loop.paused_reason = reason
            clear_loop_schedule_fields(loop, true)
            loop.pending_extra = false
            loop.pending_extra_at = nil
            notify(
                "error",
                string.format(
                    "Loop %s paused after %d consecutive failures: %s",
                    loop.id,
                    loop.consecutive_failures,
                    reason
                )
            )
            return
        end
        local resumed_due = loop.state == "waiting" and loop.next_due_at ~= nil and loop.next_due_at <= now
        if was_paused then
            loop.state = "paused"
            loop.paused_reason = restore_reason or "paused by user"
            clear_loop_schedule_fields(loop, true)
        elseif loop.state == "paused" then
            loop.paused_reason = loop.paused_reason or "paused by user"
            clear_loop_schedule_fields(loop, true)
        elseif resumed_due then
            loop.state = "waiting"
            loop.paused_reason = nil
        else
            loop.state = "waiting"
            loop.paused_reason = nil
            if kind == "extra" then
                restore_extra_schedule(state, loop, preserve, preserve_wall, now)
            else
                schedule_waiting_after_round(state, loop, now)
            end
        end
        notify(
            "warn",
            string.format(
                "Loop %s iteration failed (%d/%d): %s",
                loop.id,
                loop.consecutive_failures,
                max_failures,
                reason
            )
        )
        return
    end
    loop.consecutive_failures = 0
    if
        type(loop.until_marker) == "string"
        and loop.until_marker ~= ""
        and type(info.final_text) == "string"
        and string.find(info.final_text, loop.until_marker, 1, true)
    then
        remove_loop_internal(state, loop)
        notify("info", "Loop " .. loop.id .. " finished (completion condition met)")
        return
    end
    if loop.max_iterations and loop.iterations >= loop.max_iterations then
        remove_loop_internal(state, loop)
        notify("info", "Loop " .. loop.id .. " finished (max iterations reached)")
        return
    end
    if now >= loop.expires_at then
        remove_loop_internal(state, loop)
        notify("warn", "Loop " .. loop.id .. " expired")
        return
    end
    if loop.pace == "auto" and kind == "extra" then
        if finish_self_paced_extra(loop, info, now) then
            remove_loop_internal(state, loop)
            notify("info", "Loop " .. loop.id .. " finished (self-paced next=stop)")
            return
        end
    end
    local resumed_due = loop.state == "waiting" and loop.next_due_at ~= nil and loop.next_due_at <= now
    if loop.pace == "auto" and kind ~= "extra" and (was_paused or loop.state == "paused" or resumed_due) then
        local parsed = parse_self_paced_marker(loop, info)
        if parsed and parsed.action == "stop" then
            remove_loop_internal(state, loop)
            notify("info", "Loop " .. loop.id .. " finished (self-paced next=stop)")
            return
        end
    end
    if was_paused then
        loop.state = "paused"
        loop.paused_reason = restore_reason or "paused by user"
        clear_loop_schedule_fields(loop, true)
    elseif loop.state == "paused" then
        loop.paused_reason = loop.paused_reason or "paused by user"
        clear_loop_schedule_fields(loop, true)
    elseif resumed_due then
        loop.state = "waiting"
        loop.paused_reason = nil
    else
        loop.state = "waiting"
        loop.paused_reason = nil
        if kind == "extra" then
            restore_extra_schedule(state, loop, preserve, preserve_wall, now)
        elseif loop.pace == "auto" then
            if apply_self_paced_schedule(loop, info, now) == "stop" then
                remove_loop_internal(state, loop)
                notify("info", "Loop " .. loop.id .. " finished (self-paced next=stop)")
            end
        else
            schedule_waiting_after_round(state, loop, now)
        end
    end
end

---@param state pi.LoopSessionState
---@param session pi.Session
---@param now integer
local function after_run_transition(state, session, now)
    if not state or state._invalid then
        return
    end
    if state.processing then
        state.process_pending = true
        return
    end
    if process_session then
        process_session(state, session, now)
    end
    if commit then
        commit(state, session, now)
    end
end

---@param state pi.LoopSessionState
---@param loop pi.LoopInternal
---@param reason string
---@param now integer
local function fail_start(state, loop, reason, now)
    local session = state.session
    local ar = state.active_run
    local text = tostring(reason or "loop round failed")
    if type(loop) == "table" and loop.context == "fresh" then
        local round_iteration = (ar and tonumber(ar.iteration)) or loop.iterations
        local title = (ar and type(ar.title) == "string" and ar.title ~= "" and ar.title) or loop_title(loop)
        local started_mono = loop.last_started_at
        local duration_ms = started_mono and math.max(0, now - started_mono) or nil
        local round_session_id = (ar and ar.round_session_id) or loop.round_session_id
        local round_session_file = loop.round_session_file
        record_round_settled(session, state, loop.id, round_iteration, "failed", {
            title = title,
            round_session_id = round_session_id,
            round_session_file = round_session_file,
            started_at = ar and ar.started_at_wall or nil,
            settled_at = wall_now_ms(),
            duration_ms = duration_ms,
            error = text,
        })
        local kind = round_session_id and "round_failed" or "start_failed"
        local message = round_session_id
                and string.format(
                    "%s · Round #%d failed after %s: %s",
                    title,
                    round_iteration,
                    short_duration(duration_ms or 0),
                    text
                )
            or string.format("%s · failed to start: %s", title, text)
        emit_loop_event(session, state, loop, kind, "error", message, {
            iteration = round_iteration,
            session_id = round_session_id,
            title = title,
        })
    end
    state.active_run = nil
    state.running_loop_id = nil
    state.dirty = true
    if loop.round_status == "running" then
        loop.round_status = "failed"
    end
    loop.consecutive_failures = loop.consecutive_failures + 1
    loop.state = "paused"
    loop.paused_reason = reason
    clear_loop_schedule_fields(loop, true)
    loop.pending_extra = false
    loop.pending_extra_at = nil
    notify("error", "Loop " .. loop.id .. " paused: " .. reason)
end

start_loop = function(state, session, loop, kind, now)
    if not state or state._invalid or not loop or state.loops[loop.id] ~= loop then
        return
    end
    if not can_run_more(loop, now) then
        if now >= loop.expires_at then
            close_loop(state, session, loop, "expired")
            notify("warn", "Loop " .. loop.id .. " expired")
        else
            close_loop(state, session, loop, "max_iterations")
            notify("info", "Loop " .. loop.id .. " finished (max iterations reached)")
        end
        return
    end
    if loop.prompt_source ~= "literal" then
        local resolved, resolve_err = resolve_default_prompt(session.cwd)
        if resolved then
            loop.prompt = resolved.text
            loop.prompt_source = resolved.source
            loop.prompt_path = resolved.path
            loop.prompt_truncated = resolved.truncated
        else
            notify(
                "warn",
                "Loop "
                    .. loop.id
                    .. ": failed to resolve loop prompt; keeping previous prompt ("
                    .. tostring(resolve_err or "unknown error")
                    .. ")"
            )
        end
    end
    state.next_token = state.next_token + 1
    local token = state.next_token
    local preserve_due = loop.next_due_at
    local preserve_wall = loop.next_wall_ms
    local was_paused = loop.state == "paused"
    local restore_reason = loop.paused_reason
    if kind == "extra" then
        loop.pending_extra = false
        loop.pending_extra_at = nil
    end
    loop.state = "running"
    loop.iterations = loop.iterations + 1
    loop.last_started_at = now
    loop.paused_reason = nil
    local context = loop.context == "fresh" and "fresh" or "reuse"
    if context == "reuse" then
        loop.round_session_id = type(session.id) == "string" and session.id ~= "" and session.id or nil
        loop.round_session_file = type(session.session_file) == "string"
                and session.session_file ~= ""
                and session.session_file
            or nil
        loop.round_status = "running"
    end
    if kind ~= "extra" then
        clear_loop_schedule_fields(loop, true)
    end
    state.running_loop_id = loop.id
    state.active_run = {
        loop_id = loop.id,
        iteration = loop.iterations,
        title = loop_title(loop),
        started_at_wall = wall_now_ms(),
        token = token,
        kind = kind,
        context = context,
        owner = context == "fresh" and "round" or "parent",
        round_handle = nil,
        round_session_id = nil,
        preserve_due_at = kind == "extra" and preserve_due or nil,
        preserve_wall_ms = kind == "extra" and preserve_wall or nil,
        was_paused = kind == "extra" and was_paused or false,
        restore_paused_reason = kind == "extra" and was_paused and restore_reason or nil,
    }
    state.dirty = true
    local loop_id = loop.id
    local iteration = loop.iterations

    if context == "fresh" then
        local Sub = get_subsessions()
        if not Sub or type(Sub.spawn_round) ~= "function" then
            fail_start(state, loop, "pi.subsessions.spawn_round unavailable", current_ms())
            after_run_transition(state, session, current_ms())
            return
        end

        local function on_started(child)
            if state._invalid then
                return
            end
            local ar = state.active_run
            if not ar or ar.token ~= token or ar.loop_id ~= loop_id or ar.context ~= "fresh" then
                return
            end
            local current = state.loops[loop_id]
            if not current then
                return
            end
            local child_id = type(child) == "table" and type(child.id) == "string" and child.id ~= "" and child.id
                or nil
            local child_file = type(child) == "table"
                    and type(child.session_file) == "string"
                    and child.session_file ~= ""
                    and child.session_file
                or nil
            current.round_session_id = child_id
            current.round_session_file = child_file
            current.round_status = "running"
            ar.round_session_id = child_id
            state.dirty = true
            commit(state, session, current_ms())
            record_round_started(session, state, current, {
                iteration = iteration,
                round_session_id = child_id,
                round_session_file = child_file,
                started_at = ar.started_at_wall or wall_now_ms(),
            })
            emit_loop_event(
                session,
                state,
                current,
                "round_started",
                "info",
                string.format("%s · Round #%d started", loop_title(current), iteration),
                { iteration = iteration, session_id = child_id }
            )
        end

        local function on_settled(info)
            if state._invalid then
                return
            end
            local ar = state.active_run
            if not ar or ar.token ~= token or ar.loop_id ~= loop_id or ar.context ~= "fresh" then
                return
            end
            if type(info) ~= "table" then
                info = {}
            end
            local aborted = info.aborted == true or info.status == "aborted"
            local is_error = info.error == true or info.status == "failed"
            local status = aborted and "aborted" or (is_error and "failed" or "completed")
            local current = state.loops[loop_id]
            local round_iteration = tonumber(ar.iteration) or iteration
            local title = type(ar.title) == "string" and ar.title ~= "" and ar.title or loop_title(current or loop)
            local round_session_id = (type(info.session_id) == "string" and info.session_id ~= "" and info.session_id)
                or (current and current.round_session_id)
                or ar.round_session_id
            local round_session_file = (
                type(info.session_file) == "string"
                and info.session_file ~= ""
                and info.session_file
            )
                or (current and current.round_session_file)
                or nil
            if current then
                if type(info.session_id) == "string" and info.session_id ~= "" then
                    current.round_session_id = info.session_id
                    ar.round_session_id = info.session_id
                end
                if type(info.session_file) == "string" and info.session_file ~= "" then
                    current.round_session_file = info.session_file
                end
                current.round_status = status
            end
            local normalized = {}
            for key, value in pairs(info) do
                normalized[key] = value
            end
            normalized.aborted = aborted
            normalized.error = is_error
            normalized.status = status
            local now2 = current_ms()
            local started_mono = (current and current.last_started_at) or loop.last_started_at
            local duration_ms = started_mono and math.max(0, now2 - started_mono) or nil
            local settled_wall = wall_now_ms()
            local headline = record_round_settled(session, state, loop_id, round_iteration, status, {
                title = title,
                round_session_id = round_session_id,
                round_session_file = round_session_file,
                started_at = ar.started_at_wall,
                settled_at = settled_wall,
                duration_ms = duration_ms,
                final_text = info.final_text,
                error = info.error_message,
            })
            local dur = short_duration(duration_ms or 0)
            local event_loop = current or { id = loop_id, context = "fresh", title = title }
            local kind, severity, message
            if status == "completed" then
                kind = current and "round_finished" or "finished_after_stop"
                severity = "ok"
                message = string.format("%s · Round #%d finished in %s", title, round_iteration, dur)
                if headline then
                    message = message .. " — " .. headline
                end
            elseif status == "failed" then
                kind = current and "round_failed" or "failed_after_stop"
                severity = "error"
                local err = type(info.error_message) == "string" and vim.trim(info.error_message:gsub("[\r\n]+", " "))
                    or ""
                message = string.format(
                    "%s · Round #%d failed after %s%s%s",
                    title,
                    round_iteration,
                    dur,
                    err ~= "" and (": " .. err) or "",
                    current and "" or " (loop stopped)"
                )
            else
                kind = current and "round_aborted" or "aborted_after_stop"
                severity = "warn"
                message = string.format(
                    "%s · Round #%d aborted after %s%s",
                    title,
                    round_iteration,
                    dur,
                    current and "" or " (loop stopped)"
                )
            end
            if not current then
                state.active_run = nil
                state.running_loop_id = nil
                state.dirty = true
                emit_loop_event(session, state, event_loop, kind, severity, message, {
                    iteration = round_iteration,
                    session_id = round_session_id,
                    title = title,
                })
                after_run_transition(state, session, now2)
                return
            end
            finish_settled_run(state, session, current, ar, normalized, now2)
            trim_loop_rounds(session, loop_id)
            emit_loop_event(session, state, current, kind, severity, message, {
                iteration = round_iteration,
                session_id = round_session_id,
            })
            if state.loops[loop_id] == nil then
                local reason, close_kind, close_severity = "finished", "finished", "ok"
                if
                    status == "completed"
                    and type(current.until_marker) == "string"
                    and current.until_marker ~= ""
                    and type(info.final_text) == "string"
                    and string.find(info.final_text, current.until_marker, 1, true)
                then
                    reason, close_kind = "completion condition met", "until_met"
                elseif current.max_iterations and round_iteration >= current.max_iterations then
                    reason, close_kind = "max iterations reached", "max_iterations"
                elseif now2 >= current.expires_at then
                    reason, close_kind, close_severity = "expired", "expired", "warn"
                elseif current.pace == "auto" then
                    reason, close_kind = "self-paced stop", "finished"
                end
                history_record(session, state, "record_loop_closed", {
                    loop_id = loop_id,
                    closed_at = settled_wall,
                    close_reason = close_kind,
                    state = "finished",
                    title = title,
                })
                emit_loop_event(
                    session,
                    state,
                    event_loop,
                    close_kind,
                    close_severity,
                    string.format("%s finished (%s)", title, reason),
                    {
                        iteration = round_iteration,
                        title = title,
                    }
                )
            end
            after_run_transition(state, session, now2)
        end

        local function on_error(err, child)
            if state._invalid then
                return
            end
            local ar = state.active_run
            if not ar or ar.token ~= token or ar.loop_id ~= loop_id or ar.context ~= "fresh" then
                return
            end
            local text = tostring(err or "fresh round failed")
            local lower = text:lower()
            local current = state.loops[loop_id]
            local round_iteration = tonumber(ar.iteration) or iteration
            local title = type(ar.title) == "string" and ar.title ~= "" and ar.title or loop_title(current or loop)
            local round_session_id = (
                type(child) == "table"
                and type(child.id) == "string"
                and child.id ~= ""
                and child.id
            )
                or (current and current.round_session_id)
                or ar.round_session_id
            local round_session_file = (
                type(child) == "table"
                and type(child.session_file) == "string"
                and child.session_file ~= ""
                and child.session_file
            )
                or (current and current.round_session_file)
                or nil
            if current and type(child) == "table" then
                if type(child.id) == "string" and child.id ~= "" then
                    current.round_session_id = child.id
                    ar.round_session_id = child.id
                end
                if type(child.session_file) == "string" and child.session_file ~= "" then
                    current.round_session_file = child.session_file
                end
            end
            local is_abort = lower:find("abort", 1, true) or lower:find("cancel", 1, true)
            if is_abort then
                local now2 = current_ms()
                local started_mono = (current and current.last_started_at) or loop.last_started_at
                local duration_ms = started_mono and math.max(0, now2 - started_mono) or nil
                record_round_settled(session, state, loop_id, round_iteration, "aborted", {
                    title = title,
                    round_session_id = round_session_id,
                    round_session_file = round_session_file,
                    started_at = ar.started_at_wall,
                    settled_at = wall_now_ms(),
                    duration_ms = duration_ms,
                    error = text,
                })
                local event_loop = current or { id = loop_id, context = "fresh", title = title }
                local message = string.format(
                    "%s · Round #%d aborted after %s%s",
                    title,
                    round_iteration,
                    short_duration(duration_ms or 0),
                    current and "" or " (loop stopped)"
                )
                if current then
                    current.round_status = "aborted"
                    finish_settled_run(state, session, current, ar, {
                        aborted = true,
                        error = false,
                        status = "aborted",
                    }, now2)
                    trim_loop_rounds(session, loop_id)
                else
                    state.active_run = nil
                    state.running_loop_id = nil
                    state.dirty = true
                end
                emit_loop_event(
                    session,
                    state,
                    event_loop,
                    current and "round_aborted" or "aborted_after_stop",
                    "warn",
                    message,
                    {
                        iteration = round_iteration,
                        session_id = round_session_id,
                        title = title,
                    }
                )
                after_run_transition(state, session, now2)
                return
            end
            if current then
                current.round_status = "failed"
            end
            fail_start(state, current or loop, text, current_ms())
            after_run_transition(state, session, current_ms())
        end

        local spawn_opts = {
            loop_id = loop_id,
            iteration = iteration,
            prompt = build_fresh_prompt(session, loop, iteration),
            name = "loop " .. loop_id .. " #" .. iteration,
        }
        local handlers = {
            on_started = on_started,
            on_settled = on_settled,
            on_error = on_error,
        }
        local ok_spawn, handle_or_err = pcall(Sub.spawn_round, session, spawn_opts, handlers)
        if not ok_spawn then
            local ar = state.active_run
            if ar and ar.token == token and ar.loop_id == loop_id then
                fail_start(state, loop, "spawn_round failed: " .. tostring(handle_or_err), current_ms())
                after_run_transition(state, session, current_ms())
            end
            return
        end
        local handle = handle_or_err
        local ar = state.active_run
        if ar and ar.token == token and ar.loop_id == loop_id then
            ar.round_handle = handle
            if handle == nil then
                fail_start(state, loop, "spawn_round returned no handle", current_ms())
                after_run_transition(state, session, current_ms())
            end
        end
        return
    end

    ---@param res any
    local function on_response(res)
        if state._invalid then
            return
        end
        local ar = state.active_run
        if not ar or ar.token ~= token or ar.loop_id ~= loop_id then
            return
        end
        local now2 = current_ms()
        local current = state.loops[loop_id]
        if not current then
            local release = false
            if type(res) == "table" then
                if res.success == false then
                    release = true
                elseif res.success == true and type(res.data) == "table" and res.data.disposition == "handled" then
                    release = true
                end
            end
            if release then
                state.active_run = nil
                state.running_loop_id = nil
                state.dirty = true
                after_run_transition(state, session, now2)
            end
            return
        end
        if type(res) ~= "table" then
            fail_start(state, current, "invalid prompt response", now2)
            after_run_transition(state, session, now2)
            return
        end
        if res.success == false then
            local reason = res.error
            if type(reason) ~= "string" or reason == "" then
                reason = res.message
            end
            if type(reason) ~= "string" or reason == "" then
                reason = "prompt failed"
            end
            fail_start(state, current, reason, now2)
            after_run_transition(state, session, now2)
            return
        end
        if res.success == true and type(res.data) == "table" and res.data.disposition == "handled" then
            complete_success(state, session, current, ar, now2)
            after_run_transition(state, session, now2)
            return
        end
    end

    local chat = session.chat
    if not chat or type(chat.submit_loop_prompt) ~= "function" then
        local fail_reason = "session chat cannot submit loop prompts"
        local ar = state.active_run
        if ar and ar.token == token and ar.loop_id == loop_id then
            fail_start(state, loop, fail_reason, current_ms())
            after_run_transition(state, session, current_ms())
        end
        return
    end
    local ok, sent = pcall(chat.submit_loop_prompt, chat, loop.prompt, {
        loop_id = loop_id,
        iteration = iteration,
        self_paced = (loop.pace == "auto"),
    }, on_response)
    if not ok then
        local ar = state.active_run
        if ar and ar.token == token and ar.loop_id == loop_id then
            fail_start(state, loop, "submit_loop_prompt failed: " .. tostring(sent), current_ms())
            after_run_transition(state, session, current_ms())
        end
        return
    end
    if sent == false then
        local ar = state.active_run
        if ar and ar.token == token and ar.loop_id == loop_id then
            fail_start(state, loop, "failed to submit loop prompt", current_ms())
            after_run_transition(state, session, current_ms())
        end
    end
end

---@param state pi.LoopSessionState
---@param now integer
local function revalidate_cron_loops(state, now)
    local wall = wall_now_ms()
    for _, loop in pairs(state.loops) do
        if loop.cron ~= nil and loop.state == "waiting" and loop.next_wall_ms ~= nil then
            local handled = false
            if loop.tz == nil then
                local provider = get_tz_provider(nil)
                if not provider then
                    pause_loop_schedule_error(state, loop, "failed to resolve timezone")
                    handled = true
                else
                    local fields = loop._next_local
                    local stored_jitter = loop._next_jitter_ms or 0
                    local mapping_changed = false
                    if type(fields) ~= "table" then
                        mapping_changed = true
                    else
                        local ok_epochs, epochs = pcall(
                            provider.local_to_epochs,
                            fields.year,
                            fields.month,
                            fields.day,
                            fields.hour,
                            fields.min,
                            fields.sec or 0
                        )
                        if not ok_epochs or type(epochs) ~= "table" or not is_finite_num(epochs[1]) then
                            mapping_changed = true
                        else
                            local earliest_ms = math.floor(epochs[1] * 1000)
                            local stored_base = loop.next_wall_ms - stored_jitter
                            if earliest_ms ~= stored_base then
                                mapping_changed = true
                            end
                        end
                    end
                    if mapping_changed then
                        local target, fields_new, jitter, err = compute_cron_wall(loop.cron, provider, wall)
                        if not target then
                            pause_loop_schedule_error(
                                state,
                                loop,
                                "failed to compute next cron occurrence: " .. tostring(err)
                            )
                        else
                            loop.next_wall_ms = target
                            loop._next_local = fields_new
                            loop._next_jitter_ms = jitter
                            local due = now + (target - wall)
                            if due <= now then
                                due = now + 1
                            end
                            loop.next_due_at = due
                            state.dirty = true
                        end
                        handled = true
                    end
                end
            end
            if not handled then
                if wall < loop.next_wall_ms then
                    local due = now + (loop.next_wall_ms - wall)
                    if due <= now then
                        due = now + 1
                    end
                    if loop.next_due_at ~= due then
                        loop.next_due_at = due
                        state.dirty = true
                    end
                elseif loop.next_due_at ~= now then
                    loop.next_due_at = now
                    state.dirty = true
                end
            end
        end
    end
end

process_session = function(state, session, now)
    if not state or state._invalid then
        return
    end
    if state.processing then
        state.process_pending = true
        return
    end
    -- A session goal owns the conversation while active: defer timed loops
    -- without consuming or rescheduling their due times. The timer re-arms at
    -- the idle fallback interval, and `M.on_goal_state_change` wakes the
    -- scheduler immediately once the goal stops being active.
    if goal_is_active(session) then
        return
    end
    state.processing = true
    state.process_pending = false
    revalidate_cron_loops(state, now)
    local guard = 0
    while guard < 1000 do
        guard = guard + 1
        if state._invalid then
            break
        end
        expire_loops(state, now)
        if state.active_run then
            break
        end
        if not is_idle(session) then
            break
        end
        local due = collect_due(state, now)
        if #due == 0 then
            break
        end
        local candidate = due[1].loop
        local kind = candidate.pending_extra and "extra" or "scheduled"
        start_loop(state, session, candidate, kind, now)
        if state.active_run then
            break
        end
    end
    state.processing = false
    state.process_pending = false
end

---@param state pi.LoopSessionState
---@return string
local function generate_id(state)
    for _ = 1, 200 do
        local parts = {}
        for i = 1, 8 do
            parts[i] = string.format("%x", math.random(0, 15))
        end
        local id = table.concat(parts)
        if not state.loops[id] then
            return id
        end
    end
    local seed = state.next_seq + 1
    for attempt = 0, 1000 do
        local id = string.format("%08x", (seed + attempt) % 4294967296)
        if not state.loops[id] then
            return id
        end
    end
    error("pi.loop: unable to allocate a unique loop id")
end

---@param ms integer
---@return string
format_duration = function(ms)
    if ms % 86400000 == 0 then
        return string.format("%dd", ms / 86400000)
    end
    if ms % 3600000 == 0 then
        return string.format("%dh", ms / 3600000)
    end
    if ms % 60000 == 0 then
        return string.format("%dm", ms / 60000)
    end
    return string.format("%.1fs", ms / 1000)
end

--- Length in bytes of the UTF-8 character starting at byte `b`.
---@param b integer
---@return integer
local function utf8_char_len(b)
    if b < 0x80 then
        return 1
    elseif b < 0xe0 then
        return 2
    elseif b < 0xf0 then
        return 3
    end
    return 4
end

--- Truncate `text` to at most `max_width` display columns, appending `…`.
---@param text string
---@param max_width integer
---@return string
local function truncate_text(text, max_width)
    if vim.fn.strdisplaywidth(text) <= max_width then
        return text
    end
    if max_width <= 1 then
        return "…"
    end
    local target = max_width - 1
    local acc, end_byte, i, n = 0, 0, 1, #text
    while i <= n do
        local len = utf8_char_len(text:byte(i))
        local char_width = vim.fn.strdisplaywidth(text:sub(i, i + len - 1))
        if acc + char_width > target then
            break
        end
        acc = acc + char_width
        end_byte = i + len - 1
        i = i + len
    end
    return text:sub(1, end_byte) .. "…"
end

---@param loop pi.Loop
---@return string
local function loop_line(loop)
    local max_text = loop.max_iterations and ("/" .. loop.max_iterations) or ""
    local state_text = loop.state
    if loop.state == "paused" and loop.paused_reason then
        state_text = state_text .. " (" .. loop.paused_reason .. ")"
    end
    local schedule_text
    if loop.cron ~= nil then
        schedule_text = "cron=" .. loop.cron
        if type(loop.tz) == "string" and loop.tz ~= "" then
            schedule_text = schedule_text .. " tz=" .. loop.tz
        end
    else
        schedule_text = "every " .. format_duration(loop.interval_ms)
    end
    if loop.self_paced == true or loop.pace == "auto" then
        schedule_text = schedule_text .. " pace=auto"
    end
    schedule_text = schedule_text .. " context=" .. (loop.context == "fresh" and "fresh" or "reuse")
    if type(loop.round_session_id) == "string" and loop.round_session_id ~= "" then
        schedule_text = schedule_text .. " round_session_id=" .. loop.round_session_id
    end
    if type(loop.round_session_file) == "string" and loop.round_session_file ~= "" then
        schedule_text = schedule_text .. " round_session_file=" .. loop.round_session_file
    end
    if type(loop.round_status) == "string" and loop.round_status ~= "" then
        schedule_text = schedule_text .. " round_status=" .. loop.round_status
    end
    if type(loop.last_delay_ms) == "number" then
        schedule_text = schedule_text .. " last_delay_ms=" .. tostring(loop.last_delay_ms)
    end
    if type(loop.last_delay_source) == "string" and loop.last_delay_source ~= "" then
        schedule_text = schedule_text .. " last_delay_source=" .. loop.last_delay_source
    end
    if type(loop.last_delay_reason) == "string" and loop.last_delay_reason ~= "" then
        schedule_text = schedule_text .. " last_delay_reason=" .. loop.last_delay_reason:gsub("[\r\n]+", " ")
    end
    if type(loop.last_paced_at) == "number" then
        schedule_text = schedule_text .. " last_paced_at=" .. tostring(loop.last_paced_at)
    end
    return string.format(
        "%s [%s] %d%s source=%s %s %s",
        loop.id,
        state_text,
        loop.iterations,
        max_text,
        prompt_source_of(loop),
        schedule_text,
        truncate_text(loop.prompt, 80)
    )
end

---@param loop pi.Loop
---@return string
local function loop_status_text(loop)
    local max_text = loop.max_iterations and ("/" .. loop.max_iterations) or ""
    local parts = {
        "id=" .. loop.id,
        "state=" .. loop.state,
        "iterations=" .. loop.iterations .. max_text,
    }
    if loop.cron ~= nil then
        parts[#parts + 1] = "cron=" .. loop.cron
        if type(loop.tz) == "string" and loop.tz ~= "" then
            parts[#parts + 1] = "tz=" .. loop.tz
        end
    else
        parts[#parts + 1] = "interval=" .. format_duration(loop.interval_ms)
    end
    if loop.self_paced == true or loop.pace == "auto" then
        parts[#parts + 1] = "pace=auto"
    end
    parts[#parts + 1] = "context=" .. (loop.context == "fresh" and "fresh" or "reuse")
    if type(loop.round_session_id) == "string" and loop.round_session_id ~= "" then
        parts[#parts + 1] = "round_session_id=" .. loop.round_session_id
    end
    if type(loop.round_session_file) == "string" and loop.round_session_file ~= "" then
        parts[#parts + 1] = "round_session_file=" .. loop.round_session_file
    end
    if type(loop.round_status) == "string" and loop.round_status ~= "" then
        parts[#parts + 1] = "round_status=" .. loop.round_status
    end
    parts[#parts + 1] = "source=" .. prompt_source_of(loop)
    parts[#parts + 1] = "prompt=" .. truncate_text(loop.prompt, 120)
    if loop.next_due_at then
        parts[#parts + 1] = "next_due_at=" .. tostring(loop.next_due_at)
    end
    if loop.cron ~= nil and loop.next_wall_ms ~= nil then
        parts[#parts + 1] = "next_wall_ms=" .. tostring(loop.next_wall_ms)
    end
    if loop.paused_reason then
        parts[#parts + 1] = "paused_reason=" .. loop.paused_reason
    end
    if loop.consecutive_failures > 0 then
        parts[#parts + 1] = "consecutive_failures=" .. tostring(loop.consecutive_failures)
    end
    if type(loop.until_marker) == "string" and loop.until_marker ~= "" then
        parts[#parts + 1] = "until=" .. loop.until_marker
    end
    if type(loop.last_delay_ms) == "number" then
        parts[#parts + 1] = "last_delay_ms=" .. tostring(loop.last_delay_ms)
    end
    if type(loop.last_delay_source) == "string" and loop.last_delay_source ~= "" then
        parts[#parts + 1] = "last_delay_source=" .. loop.last_delay_source
    end
    if type(loop.last_delay_reason) == "string" and loop.last_delay_reason ~= "" then
        parts[#parts + 1] = "last_delay_reason=" .. loop.last_delay_reason:gsub("[\r\n]+", " ")
    end
    if type(loop.last_paced_at) == "number" then
        parts[#parts + 1] = "last_paced_at=" .. tostring(loop.last_paced_at)
    end
    return table.concat(parts, " ")
end

---@param text string
---@return string[]
local function split_tokens(text)
    local tokens = {}
    for token in text:gmatch("%S+") do
        tokens[#tokens + 1] = token
    end
    return tokens
end

---@param session pi.Session
local function notify_list(session)
    local loops = M.list(session)
    if #loops == 0 then
        notify("info", "No loops")
        return
    end
    local lines = {}
    for _, loop in ipairs(loops) do
        lines[#lines + 1] = loop_line(loop)
    end
    notify("info", table.concat(lines, "\n"))
end

---@param session pi.Session
---@param id? string
local function notify_status(session, id)
    local result, err = M.status(session, id)
    if err then
        notify("warn", err)
        return
    end
    if type(result) == "table" and result.id then
        notify("info", loop_status_text(result))
        return
    end
    if type(result) == "table" then
        local lines = {}
        for _, loop in ipairs(result) do
            lines[#lines + 1] = loop_status_text(loop)
        end
        notify("info", table.concat(lines, "\n"))
        return
    end
    notify("info", "No loops")
end

---@param session pi.Session
---@param command string
---@param id? string
---@return boolean
local function run_management(session, command, id)
    if command == "list" then
        notify_list(session)
        return true
    end
    if command == "status" then
        notify_status(session, id)
        return true
    end
    if command == "pause" then
        local loop, err = M.pause(session, id)
        if not loop then
            notify("error", err or "failed to pause loop")
        end
        return true
    end
    if command == "resume" then
        local loop, err = M.resume(session, id)
        if not loop then
            notify("error", err or "failed to resume loop")
        end
        return true
    end
    if command == "run" then
        local loop, err = M.run_now(session, id)
        if not loop then
            notify("error", err or "failed to run loop")
        else
            notify("info", "Loop " .. loop.id .. " run now")
        end
        return true
    end
    if command == "stop" then
        local loop, err = M.stop(session, id)
        if not loop then
            notify("error", err or "failed to stop loop")
        end
        return true
    end
    return false
end

---@param text string
---@param pos integer
---@return integer
local function skip_ws_at(text, pos)
    local n = #text
    while pos <= n do
        local ch = text:sub(pos, pos)
        if not ch:match("%s") then
            break
        end
        pos = pos + 1
    end
    return pos
end

--- Parse `/loop` start arguments.
---@param text string
---@return table|nil, string|nil
function M.parse_start_args(text)
    if type(text) ~= "string" then
        return nil, "expected a string"
    end
    local trimmed = vim.trim(text)
    local n = #trimmed
    ---@type string[]
    local warnings = {}
    local interval_ms = nil
    local max_iterations = nil
    local expires_in_ms = nil
    local until_marker = nil
    local cron_expr = nil
    local at_expr = nil
    local tz_value = nil
    local pace_value = nil
    local context_value = nil
    local has_max = false
    local has_for = false
    local has_until = false
    local has_cron = false
    local has_at = false
    local has_tz = false
    local has_pace = false
    local has_context = false
    local pos = skip_ws_at(trimmed, 1)
    if pos <= n then
        local word = trimmed:sub(pos):match("^%S+") or ""
        local is_option = false
        for _, prefix in ipairs({ "max=", "for=", "until=", "cron=", "at=", "tz=", "pace=", "context=" }) do
            if word:sub(1, #prefix) == prefix then
                is_option = true
                break
            end
        end
        if not is_option and looks_duration_token(word) then
            local ms, err = parse_duration_token(word)
            if not ms then
                return nil, err
            end
            if ms < MIN_INTERVAL_MS then
                warnings[#warnings + 1] = string.format("interval %s is below the 1m minimum; clamping to 1m", word)
                ms = MIN_INTERVAL_MS
            end
            interval_ms = ms
            pos = pos + #word
        end
    end
    while true do
        pos = skip_ws_at(trimmed, pos)
        if pos > n then
            break
        end
        local key = nil
        for _, prefix in ipairs({ "max=", "for=", "until=", "cron=", "at=", "tz=", "pace=", "context=" }) do
            if trimmed:sub(pos, pos + #prefix - 1) == prefix then
                key = prefix
                break
            end
        end
        if not key then
            local word = trimmed:sub(pos):match("^%S+") or ""
            if looks_duration_token(word) then
                if interval_ms ~= nil then
                    return nil, "duplicate interval option"
                end
                local ms, err = parse_duration_token(word)
                if not ms then
                    return nil, err
                end
                if ms < MIN_INTERVAL_MS then
                    warnings[#warnings + 1] = string.format("interval %s is below the 1m minimum; clamping to 1m", word)
                    ms = MIN_INTERVAL_MS
                end
                interval_ms = ms
                pos = pos + #word
            else
                break
            end
        else
            local name = key:sub(1, -2)
            local value_start = pos + #key
            local value = nil
            local next_pos = value_start
            if name == "cron" or name == "at" or name == "tz" or name == "pace" or name == "context" then
                local ch = value_start <= n and trimmed:sub(value_start, value_start) or ""
                if ch == '"' or ch == "'" then
                    local close = trimmed:find(ch, value_start + 1, true)
                    if not close then
                        return nil, "unterminated quote in " .. key .. " value"
                    end
                    value = trimmed:sub(value_start + 1, close - 1)
                    local after = close + 1
                    if after <= n and not trimmed:sub(after, after):match("%s") then
                        return nil, "unexpected characters after quoted " .. name .. " value"
                    end
                    next_pos = after
                end
            end
            if value == nil then
                local rest = value_start <= n and trimmed:sub(value_start) or ""
                local word = rest:match("^%S+") or ""
                value = word
                next_pos = value_start + #word
            end
            pos = next_pos
            if name == "max" then
                if has_max then
                    return nil, "duplicate max= option"
                end
                has_max = true
                if value == "" or not value:match("^%d+$") then
                    return nil, "max must be a positive integer"
                end
                local parsed = tonumber(value)
                if not parsed or parsed ~= parsed or parsed <= 0 or parsed == math.huge then
                    return nil, "max must be a positive integer"
                end
                max_iterations = math.floor(parsed)
            elseif name == "for" then
                if has_for then
                    return nil, "duplicate for= option"
                end
                has_for = true
                if value == "" then
                    return nil, "for= requires a duration"
                end
                local ms, err = parse_duration_token(value)
                if not ms then
                    return nil, "invalid for= duration: " .. (err or value)
                end
                if ms > MAX_TTL_MS then
                    return nil, "for= duration cannot exceed 30 days"
                end
                expires_in_ms = ms
            elseif name == "until" then
                if has_until then
                    return nil, "duplicate until= option"
                end
                has_until = true
                if value == "" then
                    return nil, "until= requires completion text"
                end
                until_marker = value
            elseif name == "cron" then
                if has_cron then
                    return nil, "duplicate cron= option"
                end
                has_cron = true
                if has_at then
                    return nil, "cron= and at= cannot be combined"
                end
                local Cron = get_cron()
                if not Cron or type(Cron.normalize) ~= "function" then
                    return nil, "pi.cron unavailable"
                end
                local canonical, err = Cron.normalize(value)
                if not canonical then
                    return nil, "invalid cron= expression: " .. tostring(err or value)
                end
                cron_expr = canonical
            elseif name == "at" then
                if has_at then
                    return nil, "duplicate at= option"
                end
                has_at = true
                if has_cron then
                    return nil, "cron= and at= cannot be combined"
                end
                local Cron = get_cron()
                if not Cron or type(Cron.parse_at) ~= "function" then
                    return nil, "pi.cron unavailable"
                end
                local canonical, err = Cron.parse_at(value)
                if not canonical then
                    return nil, "invalid at= time: " .. tostring(err or value)
                end
                at_expr = canonical
            elseif name == "tz" then
                if has_tz then
                    return nil, "duplicate tz= option"
                end
                has_tz = true
                if value == "" then
                    return nil, "tz= requires a timezone"
                end
                tz_value = value
            elseif name == "pace" then
                if has_pace then
                    return nil, "duplicate pace= option"
                end
                has_pace = true
                if value ~= "auto" and value ~= "fixed" then
                    return nil, "pace must be auto or fixed"
                end
                pace_value = value
            elseif name == "context" then
                if has_context then
                    return nil, "duplicate context= option"
                end
                has_context = true
                if value ~= "fresh" and value ~= "reuse" then
                    return nil, "context must be fresh or reuse"
                end
                context_value = value
            end
        end
    end
    local is_cron = cron_expr ~= nil or at_expr ~= nil
    if is_cron and interval_ms ~= nil then
        return nil, "cron/at cannot be combined with an interval duration"
    end
    if pace_value == "auto" and is_cron then
        return nil, "pace=auto cannot be combined with cron=/at="
    end
    if tz_value ~= nil and not is_cron then
        return nil, "tz= requires cron= or at="
    end
    local opts = {
        expires_in_ms = expires_in_ms or MAX_TTL_MS,
        warnings = warnings,
    }
    if is_cron then
        opts.cron = cron_expr or at_expr
        if tz_value ~= nil then
            opts.tz = tz_value
        end
    else
        opts.interval_ms = interval_ms or default_interval_ms()
    end
    if max_iterations ~= nil then
        opts.max_iterations = max_iterations
    end
    if until_marker ~= nil then
        opts.until_marker = until_marker
    end
    if pace_value ~= nil then
        opts.pace = pace_value
    end
    if context_value ~= nil then
        opts.context = context_value
    end
    if pos <= n then
        local prompt = trimmed:sub(pos)
        local prompt_err = validate_prompt(prompt)
        if prompt_err then
            return nil, prompt_err
        end
        opts.prompt = prompt
    end
    return opts, nil
end

--- Validate and normalize start options for live form validation and `M.start`.
---@param opts table
---@return table|nil, string|nil
function M.validate_start_opts(opts)
    if type(opts) ~= "table" then
        return nil, "start options table is required"
    end
    local prompt = nil
    if opts.prompt ~= nil then
        if type(opts.prompt) ~= "string" then
            return nil, "prompt must be a string"
        end
        prompt = vim.trim(opts.prompt)
        local prompt_err = validate_prompt(prompt)
        if prompt_err then
            return nil, prompt_err
        end
    end
    local pace = "fixed"
    if opts.pace ~= nil then
        if type(opts.pace) ~= "string" or (opts.pace ~= "fixed" and opts.pace ~= "auto") then
            return nil, "pace must be auto or fixed"
        end
        pace = opts.pace
    end
    local context = config_context()
    if opts.context ~= nil then
        if type(opts.context) ~= "string" or (opts.context ~= "fresh" and opts.context ~= "reuse") then
            return nil, "context must be fresh or reuse"
        end
        context = opts.context
    end
    local has_cron = opts.cron ~= nil
    local has_at = opts.at ~= nil
    if pace == "auto" and (has_cron or has_at) then
        return nil, "pace=auto cannot be combined with cron or at"
    end
    local cron_expr = nil
    local cron_tz = nil
    if has_cron or has_at then
        if has_cron and has_at then
            return nil, "cron and at cannot be combined"
        end
        if opts.interval_ms ~= nil or opts.interval ~= nil then
            return nil, "cron/at cannot be combined with an interval"
        end
        local Cron = get_cron()
        if not Cron then
            return nil, "pi.cron unavailable"
        end
        if has_cron then
            if type(opts.cron) ~= "string" or vim.trim(opts.cron) == "" then
                return nil, "cron must be a non-empty string"
            end
            local canonical, err = Cron.normalize(opts.cron)
            if not canonical then
                return nil, err or "invalid cron expression"
            end
            cron_expr = canonical
        else
            if type(opts.at) ~= "string" or vim.trim(opts.at) == "" then
                return nil, "at must be a non-empty string"
            end
            local canonical, err = Cron.parse_at(opts.at)
            if not canonical then
                return nil, err or "invalid at time"
            end
            cron_expr = canonical
        end
        if opts.tz ~= nil then
            if type(opts.tz) ~= "string" or vim.trim(opts.tz) == "" then
                return nil, "tz must be a non-empty string"
            end
            if opts.tz == "local" then
                cron_tz = nil
            else
                cron_tz = opts.tz
            end
        else
            cron_tz = config_default_tz()
        end
    elseif opts.tz ~= nil then
        return nil, "tz requires cron or at"
    end
    local is_cron = cron_expr ~= nil
    ---@type string[]
    local warnings = {}
    local interval_ms = nil
    if not is_cron then
        if opts.interval_ms ~= nil then
            local ms, err = validate_positive_ms(opts.interval_ms, "interval_ms")
            if not ms then
                return nil, err
            end
            interval_ms = ms
        elseif opts.interval ~= nil then
            if type(opts.interval) == "string" then
                local ms, err = parse_duration_token(opts.interval)
                if not ms then
                    return nil, "invalid interval: " .. (err or opts.interval)
                end
                interval_ms = ms
            elseif type(opts.interval) == "number" then
                local ms, err = validate_positive_ms(opts.interval, "interval")
                if not ms then
                    return nil, err
                end
                interval_ms = ms
            else
                return nil, "interval must be a duration string or number of milliseconds"
            end
        end
        if interval_ms == nil then
            interval_ms = default_interval_ms()
        end
        if interval_ms < MIN_INTERVAL_MS then
            warnings[#warnings + 1] = "interval is below the 1m minimum; clamping to 1m"
            interval_ms = MIN_INTERVAL_MS
        end
    end
    local max_iterations = nil
    if opts.max_iterations ~= nil then
        local value, err = validate_max_iterations(opts.max_iterations)
        if not value then
            return nil, err
        end
        max_iterations = value
    end
    local expires_in_ms = nil
    if opts.expires_in_ms ~= nil then
        local ms, err = validate_positive_ms(opts.expires_in_ms, "expires_in_ms")
        if not ms then
            return nil, err
        end
        if ms > MAX_TTL_MS then
            return nil, "duration cannot exceed 30 days"
        end
        expires_in_ms = ms
    elseif opts.duration ~= nil then
        local ms = nil
        if type(opts.duration) == "string" then
            local parsed, err = parse_duration_token(opts.duration)
            if not parsed then
                return nil, "invalid duration: " .. (err or opts.duration)
            end
            ms = parsed
        elseif type(opts.duration) == "number" then
            local parsed, err = validate_positive_ms(opts.duration, "duration")
            if not parsed then
                return nil, err
            end
            ms = parsed
        else
            return nil, "duration must be a duration string or number of milliseconds"
        end
        if ms > MAX_TTL_MS then
            return nil, "duration cannot exceed 30 days"
        end
        expires_in_ms = ms
    else
        expires_in_ms = MAX_TTL_MS
    end
    local until_marker = nil
    if opts.until_marker ~= nil then
        if type(opts.until_marker) ~= "string" or vim.trim(opts.until_marker) == "" then
            return nil, "until_marker must be a non-empty string"
        end
        until_marker = opts.until_marker
    end
    return {
        prompt = prompt,
        interval_ms = interval_ms,
        pace = pace,
        context = context,
        cron = cron_expr,
        tz = cron_tz,
        max_iterations = max_iterations,
        expires_in_ms = expires_in_ms,
        until_marker = until_marker,
        warnings = warnings,
    }
end

--- Start a loop in a session.
---@param session pi.Session
---@param opts table
---@return pi.Loop|nil, string|nil
function M.start(session, opts)
    if session == nil then
        return nil, "No active session"
    end
    local normalized, validation_err = M.validate_start_opts(opts)
    if not normalized then
        return nil, validation_err
    end
    local prompt = normalized.prompt
    local prompt_source = nil
    local prompt_path = nil
    local prompt_truncated = nil
    if prompt ~= nil then
        prompt_source = "literal"
    end
    local pace = normalized.pace
    local context = normalized.context
    local interval_ms = normalized.interval_ms
    local cron_expr = normalized.cron
    local cron_tz = normalized.tz
    local max_iterations = normalized.max_iterations
    local expires_in_ms = normalized.expires_in_ms
    local until_marker = normalized.until_marker
    local warnings = normalized.warnings
    local is_cron = cron_expr ~= nil
    local existing = get_state(session)
    local active_count = 0
    if existing then
        for _ in pairs(existing.loops) do
            active_count = active_count + 1
        end
    end
    if active_count >= MAX_ACTIVE_LOOPS then
        return nil, string.format("too many active loops (max %d)", MAX_ACTIVE_LOOPS)
    end
    if prompt == nil then
        local resolved, resolve_err = resolve_default_prompt(session.cwd)
        if not resolved then
            return nil, resolve_err or "failed to resolve loop prompt"
        end
        prompt = resolved.text
        prompt_source = resolved.source
        prompt_path = resolved.path
        prompt_truncated = resolved.truncated
    end
    local state = existing
    local now = nil
    local cron_target = nil
    local cron_local = nil
    local cron_jitter = nil
    local cron_due = nil
    if is_cron then
        local provider, provider_err = get_tz_provider(cron_tz)
        if not provider then
            return nil, "invalid timezone: " .. tostring(provider_err)
        end
        now = current_ms()
        local wall = wall_now_ms()
        local target, fields, jitter, calc_err = compute_cron_wall(assert(cron_expr), provider, wall)
        if not target then
            return nil, calc_err or "failed to compute next cron occurrence"
        end
        cron_target = target
        cron_local = fields
        cron_jitter = jitter
        cron_due = now + (target - wall)
        if cron_due <= now then
            cron_due = now + 1
        end
        state = state or create_state(session)
    else
        state = state or create_state(session)
        now = current_ms()
    end
    local id = generate_id(state)
    local title = nil
    local Present = get_present()
    if Present and type(Present.title_from_prompt) == "function" then
        local ok_title, value = pcall(Present.title_from_prompt, prompt, 48)
        if ok_title and type(value) == "string" and value ~= "" then
            title = value
        end
    end
    if not title then
        title = "Fresh loop"
    end
    local launch_workspace = round_scope(session).workspace
    if type(launch_workspace) ~= "string" or launch_workspace == "" then
        launch_workspace = nil
    end
    local loop = {
        id = id,
        title = title,
        title_source = "prompt",
        prompt = prompt,
        prompt_source = prompt_source,
        prompt_path = prompt_path,
        prompt_truncated = prompt_truncated,
        interval_ms = interval_ms,
        pace = pace,
        context = context,
        cron = cron_expr,
        tz = cron_tz,
        next_wall_ms = cron_target,
        created_at = now,
        expires_at = now + expires_in_ms,
        max_iterations = max_iterations,
        iterations = 0,
        state = "waiting",
        next_due_at = is_cron and cron_due or now,
        paused_reason = nil,
        last_started_at = nil,
        last_settled_at = nil,
        consecutive_failures = 0,
        until_marker = until_marker,
        workspace = launch_workspace,
        _self_paced_warn_source = nil,
        _seq = state.next_seq,
        pending_extra = false,
        pending_extra_at = nil,
        _next_local = cron_local,
        _next_jitter_ms = cron_jitter,
    }
    state.next_seq = state.next_seq + 1
    state.loops[id] = loop
    state.dirty = true
    for _, warning in ipairs(warnings) do
        notify("warn", warning)
    end
    notify("info", "Loop " .. id .. " started")
    if context == "fresh" then
        local scope = round_scope(session)
        history_record(session, state, "record_loop_meta", {
            loop_id = id,
            title = title,
            prompt = prompt,
            prompt_source = prompt_source,
            prompt_path = prompt_path,
            prompt_truncated = prompt_truncated,
            context = context,
            pace = pace,
            interval_ms = interval_ms,
            cron = cron_expr,
            tz = cron_tz,
            max_iterations = max_iterations,
            until_marker = until_marker,
            iterations = 0,
            created_at = wall_now_ms(),
            expires_at = wall_now_ms() + expires_in_ms,
            next_wall_ms = cron_target,
            state = "waiting",
            workspace = scope.workspace,
            model = scope.model,
            thinking_level = scope.thinking_level,
        })
        emit_loop_event(session, state, loop, "started", "info", string.format("%s started", title), { iteration = 0 })
    end
    if is_cron then
        commit(state, session, now)
    else
        process_session(state, session, now)
        commit(state, session, now)
    end
    -- A fresh-context loop runs every round in a child session, so this parent
    -- never takes a turn and the title extension's usual triggers never fire.
    -- Ask it to name the session from the (resolved) loop prompt instead. Reuse
    -- loops complete normal turns, so their naming stays on the existing path.
    if context == "fresh" then
        request_loop_title(session, loop.prompt)
    end
    return snapshot(loop), nil
end

--- List loops for a session as sorted snapshots.
---@param session pi.Session
---@return pi.Loop[]
function M.list(session)
    local state = get_state(session)
    if not state then
        return {}
    end
    local result = {}
    for _, loop in ipairs(sorted_loops(state)) do
        result[#result + 1] = snapshot(loop)
    end
    return result
end

--- Read the persisted history journal for `session` (rounds + events for all
--- loops ever recorded under this session identity, including closed loops).
---@param session pi.Session
---@return { loops: table<string, table>, rounds: table<string, table[]>, events: table<string, table[]> }
function M.history(session)
    local state = get_state(session)
    local key = history_key(session, state)
    local History = get_history()
    if not key or not History or type(History.read) ~= "function" then
        return { loops = {}, rounds = {}, events = {} }
    end
    local ok, snapshot = pcall(History.read, key)
    if ok and type(snapshot) == "table" then
        snapshot.loops = type(snapshot.loops) == "table" and snapshot.loops or {}
        snapshot.rounds = type(snapshot.rounds) == "table" and snapshot.rounds or {}
        snapshot.events = type(snapshot.events) == "table" and snapshot.events or {}
        return snapshot
    end
    return { loops = {}, rounds = {}, events = {} }
end

--- Rounds recorded for `session` (optionally one loop), newest first.
---@param session pi.Session
---@param loop_id? string
---@return pi.LoopHistoryRound[]
function M.rounds(session, loop_id)
    local snapshot = M.history(session)
    local rounds = {}
    if type(loop_id) == "string" and loop_id ~= "" then
        local list = snapshot.rounds[loop_id] or {}
        for _, round in ipairs(list) do
            rounds[#rounds + 1] = vim.deepcopy(round)
        end
        return rounds
    end
    for _, list in pairs(snapshot.rounds) do
        if type(list) == "table" then
            for _, round in ipairs(list) do
                rounds[#rounds + 1] = vim.deepcopy(round)
            end
        end
    end
    table.sort(rounds, function(a, b)
        local ai = tonumber(a.iteration) or 0
        local bi = tonumber(b.iteration) or 0
        if ai ~= bi then
            return ai > bi
        end
        return tostring(a.loop_id or "") < tostring(b.loop_id or "")
    end)
    return rounds
end

---@param snap pi.Loop?
---@param session pi.Session?
---@return pi.Loop?
local function enrich_snapshot(snap, session)
    if type(snap) ~= "table" then
        return nil
    end
    local scope = round_scope(session)
    -- The workspace a loop was launched from is part of the loop's identity, so
    -- a live snapshot (or the ledger meta) wins over the session's current cwd,
    -- which may have moved after the loop started. Only fall back to the
    -- session scope when the snapshot carries no workspace at all.
    if type(snap.workspace) ~= "string" or snap.workspace == "" then
        snap.workspace = scope.workspace
    end
    snap.model = scope.model
    snap.thinking_level = scope.thinking_level
    return snap
end

--- Projected read-only view for ONE loop: the live snapshot (when present)
--- merged with its ledger rounds/events. History-only loops (closed or known
--- only from the ledger) are found by exact id. Returns nil when unknown.
---@param session pi.Session
---@param id? string
---@return pi.LoopView|nil
function M.view(session, id)
    local View = get_view()
    if not View or session == nil then
        return nil
    end
    local state = get_state(session)
    local found = nil
    if state then
        if id ~= nil then
            found = resolve_loop(state, id)
        else
            local count = 0
            for _, candidate in pairs(state.loops) do
                count = count + 1
                found = candidate
            end
            if count ~= 1 then
                found = nil
            end
        end
    end
    local loop_id = found and found.id or (type(id) == "string" and id ~= "" and id or nil)
    if loop_id == nil then
        return nil
    end
    local history = M.history(session)
    local meta = type(history.loops[loop_id]) == "table" and history.loops[loop_id] or nil
    if not found and not meta then
        return nil
    end
    local wall = wall_now_ms()
    local mono = current_ms()
    return View.build({
        live = found ~= nil,
        loop = found and enrich_snapshot(snapshot(found), session) or nil,
        meta = meta,
        rounds = history.rounds[loop_id],
        events = history.events[loop_id],
        truncated = rawget(history, "truncated"),
        now = wall,
    }, { wall_now = wall, mono_now = mono })
end

--- Project every loop this session knows about: live loops first (running,
--- waiting, paused), then loops that exist only in the ledger (closed).
---@param session pi.Session
---@param opts? { now?: integer, max_events?: integer }
---@return pi.LoopView[]
function M.views(session, opts)
    local View = get_view()
    if not View or session == nil then
        return {}
    end
    opts = type(opts) == "table" and opts or {}
    local list = {}
    local state = get_state(session)
    if state then
        for _, loop in ipairs(sorted_loops(state)) do
            list[#list + 1] = enrich_snapshot(snapshot(loop), session)
        end
    end
    local history = M.history(session)
    local wall = wall_now_ms()
    local mono = current_ms()
    return View.views(
        list,
        history,
        { now = opts.now or wall, wall_now = wall, mono_now = mono, max_events = opts.max_events }
    )
end

--- Get one loop (by id/prefix) or an overview when id is omitted.
---@param session pi.Session
---@param id? string
---@return pi.Loop|pi.Loop[]|nil, string|nil
function M.status(session, id)
    local state = get_state(session)
    if id ~= nil then
        if not state then
            return nil, "no loops"
        end
        local loop, err = resolve_loop(state, id)
        if not loop then
            return nil, err
        end
        return snapshot(loop), nil
    end
    if not state then
        return nil, "no loops"
    end
    local count = 0
    for _ in pairs(state.loops) do
        count = count + 1
    end
    if count == 0 then
        return nil, "no loops"
    end
    if count == 1 then
        for _, loop in pairs(state.loops) do
            return snapshot(loop), nil
        end
    end
    return M.list(session), nil
end

--- Pause a loop. A currently running round is not aborted.
---@param session pi.Session
---@param id? string
---@return pi.Loop|nil, string|nil
function M.pause(session, id)
    local loop, state, err = resolve_with_state(session, id)
    if not loop then
        return nil, err
    end
    if not state then
        return nil, "no loops"
    end
    if loop.state == "paused" then
        if loop.pending_extra or loop.pending_extra_at ~= nil then
            loop.pending_extra = false
            loop.pending_extra_at = nil
            state.dirty = true
            commit(state, session, current_ms())
        end
        return snapshot(loop), nil
    end
    local now = current_ms()
    loop.state = "paused"
    loop.paused_reason = "paused by user"
    clear_loop_schedule_fields(loop, true)
    loop.pending_extra = false
    loop.pending_extra_at = nil
    state.dirty = true
    notify("info", "Loop " .. loop.id .. " paused")
    if loop.context == "fresh" then
        emit_loop_event(session, state, loop, "paused", "info", string.format("%s paused", loop_title(loop)), {
            iteration = loop.iterations,
        })
    end
    commit(state, session, now)
    return snapshot(loop), nil
end

--- Resume a paused loop; starts immediately when idle, otherwise due on settle.
---@param session pi.Session
---@param id? string
---@return pi.Loop|nil, string|nil
function M.resume(session, id)
    local loop, state, err = resolve_with_state(session, id)
    if not loop then
        return nil, err
    end
    if not state then
        return nil, "no loops"
    end
    if loop.state ~= "paused" then
        return snapshot(loop), nil
    end
    local now = current_ms()
    if now >= loop.expires_at then
        remove_loop_internal(state, loop)
        notify("warn", "Loop " .. loop.id .. " expired")
        commit(state, session, now)
        return nil, "loop expired"
    end
    if loop.max_iterations and loop.iterations >= loop.max_iterations then
        remove_loop_internal(state, loop)
        notify("info", "Loop " .. loop.id .. " finished (max iterations reached)")
        commit(state, session, now)
        return nil, "loop has reached max iterations"
    end
    local next_due = now
    if loop.cron ~= nil then
        local provider, provider_err = get_tz_provider(loop.tz)
        if not provider then
            return nil, "failed to resolve timezone: " .. tostring(provider_err)
        end
        local wall = wall_now_ms()
        local target, fields, jitter, calc_err = compute_cron_wall(loop.cron, provider, wall)
        if not target then
            return nil, calc_err or "failed to compute next cron occurrence"
        end
        loop.next_wall_ms = target
        loop._next_local = fields
        loop._next_jitter_ms = jitter
        next_due = now + (target - wall)
        if next_due <= now then
            next_due = now + 1
        end
    else
        loop.next_wall_ms = nil
        loop._next_local = nil
        loop._next_jitter_ms = nil
    end
    loop.state = "waiting"
    loop.paused_reason = nil
    loop.next_due_at = next_due
    loop.pending_extra = false
    loop.pending_extra_at = nil
    state.dirty = true
    notify("info", "Loop " .. loop.id .. " resumed")
    if loop.context == "fresh" then
        emit_loop_event(session, state, loop, "resumed", "info", string.format("%s resumed", loop_title(loop)), {
            iteration = loop.iterations,
        })
    end
    process_session(state, session, now)
    commit(state, session, now)
    return snapshot(loop), nil
end

--- Run one extra round now (coalesced while busy; does not move next_due_at).
---@param session pi.Session
---@param id? string
---@return pi.Loop|nil, string|nil
function M.run_now(session, id)
    local loop, state, err = resolve_with_state(session, id)
    if not loop then
        return nil, err
    end
    if not state then
        return nil, "no loops"
    end
    local now = current_ms()
    if now >= loop.expires_at then
        remove_loop_internal(state, loop)
        notify("warn", "Loop " .. loop.id .. " expired")
        commit(state, session, now)
        return nil, "loop expired"
    end
    if loop.max_iterations and loop.iterations >= loop.max_iterations then
        return nil, "loop has reached max iterations"
    end
    if loop.context == "fresh" then
        emit_loop_event(
            session,
            state,
            loop,
            "run_now",
            "info",
            string.format("%s · Round #%d run requested", loop_title(loop), loop.iterations + 1),
            {
                iteration = loop.iterations + 1,
            }
        )
    end
    if not state.active_run and is_idle(session) then
        start_loop(state, session, loop, "extra", now)
        if state._invalid then
            return snapshot(loop), nil
        end
        if not state.active_run then
            process_session(state, session, now)
        end
        commit(state, session, now)
        return snapshot(loop), nil
    end
    if not loop.pending_extra then
        loop.pending_extra = true
        loop.pending_extra_at = now
        state.dirty = true
    end
    commit(state, session, now)
    return snapshot(loop), nil
end

--- Stop/remove a loop without aborting its current turn.
---@param session pi.Session
---@param id? string
---@return pi.Loop|nil, string|nil
function M.stop(session, id)
    local loop, state, err = resolve_with_state(session, id)
    if not loop then
        return nil, err
    end
    if not state then
        return nil, "no loops"
    end
    local continues = state.active_run ~= nil
        and state.active_run.context == "fresh"
        and state.active_run.loop_id == loop.id
    clear_loop_schedule_fields(loop, false)
    local removed = snapshot(loop)
    if loop.context == "fresh" then
        emit_loop_event(
            session,
            state,
            loop,
            "stopped",
            "warn",
            string.format(
                "%s stopped%s",
                loop_title(loop),
                continues and "; current round continues in background" or ""
            ),
            { iteration = loop.iterations }
        )
        history_record(session, state, "record_loop_closed", {
            loop_id = loop.id,
            closed_at = wall_now_ms(),
            close_reason = "stopped",
            state = "stopped",
            title = loop_title(loop),
        })
    end
    remove_loop_internal(state, loop)
    if loop.context == "fresh" then
        trim_loop_rounds(session, loop.id)
    end
    notify("info", "Loop " .. loop.id .. " stopped")
    local now = current_ms()
    process_session(state, session, now)
    commit(state, session, now)
    return removed, nil
end

--- Summary counts for statusline consumers; nil when there are no loops.
---@param session pi.Session
---@return pi.LoopSummary|nil
function M.summary(session)
    local state = get_state(session)
    if not state then
        return nil
    end
    local total, waiting, running, paused = 0, 0, 0, 0
    local earliest = nil
    local active_round = nil
    for _, loop in pairs(state.loops) do
        total = total + 1
        if loop.state == "waiting" then
            waiting = waiting + 1
            if loop.next_due_at and (earliest == nil or loop.next_due_at < earliest) then
                earliest = loop.next_due_at
            end
        elseif loop.state == "running" then
            running = running + 1
        else
            paused = paused + 1
        end
        if loop.context == "fresh" and loop.state == "running" then
            active_round = {
                iteration = loop.iterations,
                status = loop.round_status or "running",
                started_at = loop.last_started_at,
                title = loop_title(loop),
            }
        end
    end
    if not active_round and state.active_run and state.active_run.context == "fresh" then
        local ar = state.active_run
        if ar then
            local ar_id = type(ar.loop_id) == "string" and ar.loop_id or nil
            local ar_loop = ar_id and state.loops and state.loops[ar_id] or nil
            active_round = {
                iteration = tonumber(ar.iteration) or (ar_loop and ar_loop.iterations) or 0,
                status = (ar_loop and ar_loop.round_status) or "running",
                started_at = ar_loop and ar_loop.last_started_at or nil,
                title = ar.title or (ar_loop and loop_title(ar_loop)) or nil,
            }
        end
    end
    if total == 0 and not active_round then
        return nil
    end
    local result = {
        total = total,
        waiting = waiting,
        running = running,
        paused = paused,
        active_round = active_round,
    }
    if earliest ~= nil then
        result.next_due_at = earliest
    end
    return result
end

--- Handle `/loop ...` slash commands from the chat prompt.
---@param session pi.Session
---@param text string
---@return boolean
function M.handle_slash(session, text)
    if type(text) ~= "string" then
        return false
    end
    local trimmed = vim.trim(text)
    local args
    if trimmed == "/loop" then
        args = ""
    else
        local rest = trimmed:match("^/loop%s+(.*)$")
        if not rest then
            return false
        end
        args = vim.trim(rest)
    end
    if session == nil then
        notify("error", "No active session")
        return true
    end
    local tokens = split_tokens(args)
    local command = tokens[1]
    if MANAGEMENT_COMMANDS[command] then
        local extra_count = #tokens - 1
        if command == "list" then
            if extra_count > 0 then
                notify("error", "Usage: /loop list")
                return true
            end
            return run_management(session, "list", nil)
        end
        if extra_count > 1 then
            notify("error", "Usage: /loop " .. command .. " [id]")
            return true
        end
        return run_management(session, command, tokens[2])
    end
    local opts, err = M.parse_start_args(args)
    if not opts then
        notify("error", err or "invalid /loop arguments")
        return true
    end
    for _, warning in ipairs(opts.warnings or {}) do
        notify("warn", warning)
    end
    local loop, start_err = M.start(session, {
        prompt = opts.prompt,
        interval_ms = opts.interval_ms,
        cron = opts.cron,
        at = opts.at,
        tz = opts.tz,
        max_iterations = opts.max_iterations,
        expires_in_ms = opts.expires_in_ms,
        until_marker = opts.until_marker,
        pace = opts.pace,
        context = opts.context,
    })
    if not loop then
        notify("error", start_err or "failed to start loop")
    end
    return true
end

--- Handle `:PiLoop` arguments (empty args are handled by the integration).
---@param session pi.Session
---@param args string
---@return boolean
function M.run_command(session, args)
    if type(args) ~= "string" then
        args = args == nil and "" or tostring(args)
    end
    local trimmed = vim.trim(args)
    if trimmed == "" then
        notify(
            "error",
            "Usage: :PiLoop start [interval] [cron=|at=] [tz=] [max=] [for=] [until=] [pace=auto|fixed] [context=fresh|reuse] [prompt] | list | status [id] | pause|resume|run|stop [id]"
        )
        return false
    end
    if session == nil then
        notify("error", "No active session")
        return false
    end
    local tokens = split_tokens(trimmed)
    local command = tokens[1]
    local rest = trimmed:match("^%S+%s*(.*)$") or ""
    if command == "start" then
        local opts, err = M.parse_start_args(rest)
        if not opts then
            notify("error", err or "invalid loop start arguments")
            return true
        end
        for _, warning in ipairs(opts.warnings or {}) do
            notify("warn", warning)
        end
        local loop, start_err = M.start(session, {
            prompt = opts.prompt,
            interval_ms = opts.interval_ms,
            cron = opts.cron,
            at = opts.at,
            tz = opts.tz,
            max_iterations = opts.max_iterations,
            expires_in_ms = opts.expires_in_ms,
            until_marker = opts.until_marker,
            pace = opts.pace,
            context = opts.context,
        })
        if not loop then
            notify("error", start_err or "failed to start loop")
        end
        return true
    end
    if command == "list" then
        if #tokens > 1 then
            notify("error", "Usage: :PiLoop list")
            return true
        end
        return run_management(session, "list", nil)
    end
    if command == "status" then
        if #tokens > 2 then
            notify("error", "Usage: :PiLoop status [id]")
            return true
        end
        return run_management(session, "status", tokens[2])
    end
    if command == "pause" or command == "resume" or command == "run" or command == "stop" then
        if #tokens > 2 then
            notify("error", "Usage: :PiLoop " .. command .. " [id]")
            return true
        end
        return run_management(session, command, tokens[2])
    end
    notify("error", "Unknown :PiLoop subcommand: " .. tostring(command))
    return false
end

--- Handle an authoritative `agent_settled` for a loop-triggered run.
---@param session pi.Session
---@param info? { aborted?: boolean, error?: boolean, error_message?: string, final_text?: string }
function M.on_session_settled(session, info)
    local state = get_state(session)
    if not state or state._invalid then
        return
    end
    flush_pending_loop_title(session)
    local now = current_ms()
    local ar = state.active_run
    if not ar then
        process_session(state, session, now)
        commit(state, session, now)
        return
    end
    if ar.context == "fresh" then
        return
    end
    if type(info) ~= "table" then
        info = {}
    end
    local loop = state.loops[ar.loop_id]
    if not loop then
        state.active_run = nil
        state.running_loop_id = nil
        state.dirty = true
        process_session(state, session, now)
        commit(state, session, now)
        return
    end
    finish_settled_run(state, session, loop, ar, info, now)
    process_session(state, session, now)
    commit(state, session, now)
end

--- Handle a session-level busy state ending (compaction/retry): start any due
--- loop once the session is idle, without waiting for a timer poll.
---@param session pi.Session
function M.on_session_idle(session)
    local state = get_state(session)
    if not state or state._invalid then
        return
    end
    flush_pending_loop_title(session)
    if state.active_run then
        return
    end
    local now = current_ms()
    process_session(state, session, now)
    commit(state, session, now)
end

--- Re-evaluate deferred loops after a session goal changes state. When the
--- goal is still active this is a no-op; once it is not active, any due loops
--- are processed immediately instead of waiting for the fallback timer.
---@param session pi.Session
function M.on_goal_state_change(session)
    if session == nil then
        return
    end
    local state = get_state(session)
    if not state or state._invalid or state.active_run then
        return
    end
    if goal_is_active(session) then
        return
    end
    local now = current_ms()
    process_session(state, session, now)
    commit(state, session, now)
end

--- Suspend a session: flush its persisted state (or delete it when no loops
--- remain), then clear memory and stop scheduling. Synchronous and idempotent;
--- safe for VimLeavePre. A missing state is a no-op with no I/O.
---@param session pi.Session
function M.suspend(session)
    local state = get_state(session)
    if not state or state._invalid then
        return
    end
    cancel_fresh_active_run(state, "session suspended")
    if next(state.loops) ~= nil then
        save_persisted(state, session)
    else
        delete_persisted(session, state, nil)
    end
    state.dirty = false
    state._invalid = true
    state.epoch = (state.epoch or 0) + 1
    stop_and_close_timer(state)
    state.loops = {}
    state.active_run = nil
    state.running_loop_id = nil
    if sessions[session] == state then
        sessions[session] = nil
    end
    M._sync_ui(session)
end

--- Discard a session's loops and persisted records. `old_keys` (string or array)
--- covers records written under a previous session identity; works with or
--- without an in-memory state and obeys the persistence enabled guard.
---@param session pi.Session
---@param old_keys? string|string[]
function M.discard(session, old_keys)
    local state = get_state(session)
    local owner_key = nil
    local had_fresh = false
    if state then
        owner_key = state.owner_key
        for _, existing in pairs(state.loops) do
            if existing.context == "fresh" then
                had_fresh = true
                break
            end
        end
        if state.active_run and state.active_run.context == "fresh" then
            had_fresh = true
            cancel_fresh_active_run(state, "session discarded")
        end
    end
    if had_fresh or type(package.loaded["pi.subsessions"]) == "table" then
        clear_loop_rounds(session)
    end
    if state then
        state._invalid = true
        state.epoch = (state.epoch or 0) + 1
        stop_and_close_timer(state)
        state.loops = {}
        state.active_run = nil
        state.running_loop_id = nil
        state.owner_key = nil
        if sessions[session] == state then
            sessions[session] = nil
        end
    end
    local combined = {}
    add_persist_keys(combined, old_keys)
    if type(owner_key) == "string" and owner_key ~= "" then
        combined[owner_key] = true
    end
    local key_list = sorted_persist_keys(combined)
    local History = get_history()
    if had_fresh and history_enabled() and History and type(History.cleanup) == "function" then
        local hist_keys = {}
        for _, key in ipairs(key_list) do
            hist_keys[#hist_keys + 1] = key
        end
        local Store = get_store()
        if session ~= nil and Store and type(Store.keys_for_session) == "function" then
            local ok_keys, session_keys = pcall(Store.keys_for_session, session)
            if ok_keys and type(session_keys) == "table" then
                for _, value in pairs(session_keys) do
                    if type(value) == "string" and value ~= "" then
                        hist_keys[#hist_keys + 1] = value
                    end
                end
            end
        end
        if #hist_keys > 0 then
            pcall(History.cleanup, hist_keys)
        end
    end
    if session ~= nil or #key_list > 0 then
        delete_persisted(session, nil, key_list)
    end
    if session ~= nil then
        M._sync_ui(session)
    end
end

--- Whether a valid in-memory loop state exists for the session.
---@param session pi.Session
---@return boolean
function M.has_state(session)
    if session == nil then
        return false
    end
    local state = sessions[session]
    return state ~= nil and not state._invalid
end

--- Restore loops from a persisted record into `session` without starting them
--- synchronously. Invalid/expired loops are dropped and counted; the scheduled
--- idle hook processes due loops after the caller's replay/work finishes.
---@param session pi.Session
---@param record table|nil
---@param key? string
---@return integer|nil, integer, string|nil
function M.restore(session, record, key)
    if session == nil then
        return nil, 0, "No active session"
    end
    local Store = get_store()
    if not Store or type(Store.wall_to_mono) ~= "function" then
        return nil, 0, "loop store unavailable"
    end
    if type(Store.enabled) == "function" and Store.enabled() then
        mark_persist_activity(Store)
    end
    if type(record) ~= "table" or type(record.loops) ~= "table" then
        return nil, 0, "invalid loop record"
    end
    local ok_decode, loops_or_err, restored_count, dropped_count = pcall(function()
        local m1 = current_ms()
        local w1 = wall_now_ms()
        local ids = {}
        local dropped = 0
        for raw_id in pairs(record.loops) do
            if type(raw_id) == "string" then
                ids[#ids + 1] = raw_id
            else
                dropped = dropped + 1
            end
        end
        table.sort(ids)
        local loops = {}
        local restored = 0
        for _, raw_id in ipairs(ids) do
            local loop = decode_persisted_loop(Store, raw_id, record.loops[raw_id], m1, w1)
            if not loop then
                dropped = dropped + 1
            elseif restored >= MAX_ACTIVE_LOOPS then
                dropped = dropped + 1
            else
                restored = restored + 1
                loop._seq = restored
                loops[raw_id] = loop
            end
        end
        return loops, restored, dropped
    end)
    if not ok_decode then
        warn_persist_once("restore", "pi.loop: persistence restore failed: " .. tostring(loops_or_err))
        return nil, 0, "invalid loop record"
    end
    local loops = loops_or_err
    local restored = restored_count
    local dropped = dropped_count
    if restored == 0 then
        if type(key) == "string" and key ~= "" and type(Store.enabled) == "function" and Store.enabled() then
            if type(Store.delete) == "function" then
                pcall(Store.delete, key)
            end
        end
        return 0, dropped, nil
    end
    local existing = get_state(session)
    if existing and existing._invalid then
        existing = nil
    end
    if existing and next(existing.loops) ~= nil then
        return nil, 0, "session already has loops"
    end
    if existing then
        existing._invalid = true
        existing.epoch = (existing.epoch or 0) + 1
        stop_and_close_timer(existing)
        existing.active_run = nil
        existing.running_loop_id = nil
        existing.loops = {}
        if sessions[session] == existing then
            sessions[session] = nil
        end
    end
    local state = create_state(session)
    state.loops = loops
    state.next_seq = restored + 1
    state.owner_key = type(key) == "string" and key ~= "" and key or nil
    state.dirty = true
    -- Reconcile fresh rounds whose parent closed while the child was running:
    -- decode_persisted_loop marks them `interrupted`; reflect that in the
    -- history journal so both the round list and event replay tell the truth.
    for loop_id, loop in pairs(state.loops) do
        if
            loop.context == "fresh"
            and loop.round_status == "interrupted"
            and type(loop.round_session_id) == "string"
            and loop.round_session_id ~= ""
        then
            record_round_settled(session, state, loop_id, loop.iterations, "interrupted", {
                title = loop_title(loop),
                round_session_id = loop.round_session_id,
                round_session_file = loop.round_session_file,
                settled_at = wall_now_ms(),
                error = "session closed before the round settled",
                backfilled = true,
            })
            history_record(session, state, "record_event", {
                loop_id = loop_id,
                kind = "round_interrupted",
                severity = "warn",
                message = string.format(
                    "%s · Round #%d interrupted while the session was closed",
                    loop_title(loop),
                    loop.iterations
                ),
                iteration = loop.iterations,
                session_id = loop.round_session_id,
                title = loop_title(loop),
            })
        end
    end
    M._sync_ui(session, { no_auto_open = true })
    local message = string.format("Restored %d loop(s)", restored)
    if dropped > 0 then
        message = message .. string.format("; dropped %d invalid/expired", dropped)
    end
    notify("info", message)
    -- Rebuild the parent chat's recent loop event cards from the persistent
    -- journal (bounded to the most recent 8), so reopening a session does not
    -- lose the failure/completion context that used to live only in memory.
    local History = get_history()
    if History and type(History.read) == "function" then
        local hkey = history_key(session, state)
        if hkey then
            local ok_read, snapshot = pcall(History.read, hkey)
            if ok_read and type(snapshot) == "table" and type(snapshot.events) == "table" then
                local all_events = {}
                for _, list in pairs(snapshot.events) do
                    if type(list) == "table" then
                        for _, event in ipairs(list) do
                            all_events[#all_events + 1] = event
                        end
                    end
                end
                replay_loop_events(session, all_events, 8)
            end
        end
    end
    -- A restored fresh-context loop will again run its rounds in child sessions,
    -- so the parent still never completes a turn: ask the title extension to
    -- name it from the loop prompt at the first clean point (after the replay,
    -- before the scheduled idle pass may start a round). ONE request for the
    -- whole record — the extension itself skips an already-named session, so a
    -- resumed, titled session costs nothing but a handled prompt.
    local title_prompt = nil
    for _, loop in ipairs(sorted_loops(state)) do
        if loop.context == "fresh" and type(loop.prompt) == "string" and loop.prompt ~= "" then
            title_prompt = loop.prompt
            break
        end
    end
    vim.schedule(function()
        if sessions[session] == state and not state._invalid then
            request_loop_title(session, title_prompt)
            M.on_session_idle(session)
        end
    end)
    return restored, dropped, nil
end

--- Clear all loop state for a session and delete its persisted records.
--- Compatibility wrapper for `M.discard`.
---@param session pi.Session
function M.clear_session(session)
    M.discard(session)
end

--- Subscribe to loop state changes; returns an unsubscribe function.
---@param fn fun(session: pi.Session)
---@return fun()
function M.on_change(fn)
    if type(fn) ~= "function" then
        return function() end
    end
    listeners[#listeners + 1] = fn
    local active = true
    return function()
        if not active then
            return
        end
        active = false
        for index = #listeners, 1, -1 do
            if listeners[index] == fn then
                table.remove(listeners, index)
                break
            end
        end
    end
end

--- Sync chat summary, listeners and the lazily loaded panel.
---@param session pi.Session
---@param opts? { no_auto_open?: boolean }
function M._sync_ui(session, opts)
    if session == nil then
        return
    end
    local chat = session.chat
    local summary = M.summary(session)
    if chat and type(chat.set_loop_summary) == "function" then
        pcall(chat.set_loop_summary, chat, summary)
    end
    local current = {}
    for index, fn in ipairs(listeners) do
        current[index] = fn
    end
    for _, fn in ipairs(current) do
        pcall(fn, session)
    end
    local ok, Loops = pcall(require, "pi.ui.loops")
    if ok and type(Loops) == "table" and type(Loops.on_loop_change) == "function" then
        if M.summary(session) ~= nil or package.loaded["pi.ui.loops"] then
            pcall(Loops.on_loop_change, session, opts)
        end
    end
end

--- Current clock in milliseconds (injected test clock or monotonic uv.hrtime).
---@return integer
function M.now_ms()
    return current_ms()
end

--- Test hook: reset all sessions/timers/listeners/clocks and the lazy
--- LoopPrompt/LoopStore test state (overrides, warn-once, sweep state).
function M._reset()
    local previous = sessions
    sessions = {}
    for _, state in pairs(previous) do
        state._invalid = true
        state.epoch = (state.epoch or 0) + 1
        stop_and_close_timer(state)
        if state.active_run and state.active_run.context == "fresh" then
            cancel_fresh_active_run(state, "loop reset")
        end
        state.active_run = nil
        state.running_loop_id = nil
        state.loops = {}
    end
    listeners = {}
    clock.fn = nil
    wall_clock.fn = nil
    tz_provider_override.fn = nil
    random_override.fn = nil
    sweep_started = false
    persist_warned = {}
    local ok_prompt, LoopPrompt = pcall(require, "pi.loop_prompt")
    if ok_prompt and type(LoopPrompt) == "table" and type(LoopPrompt._reset) == "function" then
        pcall(LoopPrompt._reset)
    end
    local ok_store, LoopStore = pcall(require, "pi.loop_store")
    if ok_store and type(LoopStore) == "table" and type(LoopStore._reset) == "function" then
        pcall(LoopStore._reset)
    end
    local ok_history, LoopHistory = pcall(require, "pi.loop_history")
    if ok_history and type(LoopHistory) == "table" and type(LoopHistory._reset) == "function" then
        pcall(LoopHistory._reset)
    end
    local Tz = package.loaded["pi.tz"]
    if type(Tz) == "table" and type(Tz._reset) == "function" then
        pcall(Tz._reset)
    end
end

--- Test hook: override the clock (returns integer milliseconds); nil restores default.
---@param fn fun(): integer|nil
function M._set_clock(fn)
    if fn == nil then
        clock.fn = nil
        return
    end
    if type(fn) ~= "function" then
        error("pi.loop._set_clock expects a function or nil")
    end
    clock.fn = fn
end

--- Test hook: override the wall clock (returns epoch milliseconds); nil restores default.
---@param fn fun(): integer|nil
function M._set_wall_clock(fn)
    if fn == nil then
        wall_clock.fn = nil
        return
    end
    if type(fn) ~= "function" then
        error("pi.loop._set_wall_clock expects a function or nil")
    end
    wall_clock.fn = fn
end

--- Test hook: override timezone provider resolution; nil restores the default.
---@param fn (fun(zone: string|nil): pi.TzProvider|nil, string|nil)|nil
function M._set_tz_provider(fn)
    if fn == nil then
        tz_provider_override.fn = nil
        return
    end
    if type(fn) ~= "function" then
        error("pi.loop._set_tz_provider expects a function or nil")
    end
    tz_provider_override.fn = fn
end

--- Test hook: override cron jitter random source; nil restores math.random.
---@param fn (fun(max: integer): number)|nil
function M._set_random(fn)
    if fn == nil then
        random_override.fn = nil
        return
    end
    if type(fn) ~= "function" then
        error("pi.loop._set_random expects a function or nil")
    end
    random_override.fn = fn
end

--- Test hook: process due loops/timers deterministically at `now_ms` (or the clock).
---@param now_ms? integer
function M._tick(now_ms)
    local now = now_ms
    if type(now) == "number" then
        now = math.floor(now)
    else
        now = current_ms()
    end
    local entries = {}
    for session, state in pairs(sessions) do
        if not state._invalid then
            entries[#entries + 1] = { session = session, state = state }
        end
    end
    for _, entry in ipairs(entries) do
        local state = entry.state
        if not state._invalid and sessions[entry.session] == state then
            process_session(state, entry.session, now)
            commit(state, entry.session, now)
        end
    end
end

-- Exported constants and parsers reused by prompt argument completion.
M.MIN_INTERVAL_MS = MIN_INTERVAL_MS
M.MAX_TTL_MS = MAX_TTL_MS
M.DEFAULT_INTERVAL_MS = DEFAULT_INTERVAL_MS
M.looks_duration_token = looks_duration_token
M.parse_duration_token = parse_duration_token
M.MANAGEMENT_COMMANDS = MANAGEMENT_COMMANDS

return M
