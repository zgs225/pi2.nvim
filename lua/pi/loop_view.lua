--- Pure read-only projection for loops (zero I/O, zero config reads, no globals).
---
--- One task view per loop, shared by every read-only surface: chat cards, the
--- task center, the statusline, the session tree and the Loops panel. The
--- module only touches its arguments: nothing is read, written, required from
--- `pi.loop`/`pi.loop_store` or scheduled, and no state is kept between calls.
---
--- Orthogonality is the contract. A loop has a PHASE (`running`/`waiting`/
--- `paused`/`closed`/`unknown`), and each round has its own OUTCOME
--- (`running`/`completed`/`failed`/`aborted`/`interrupted`) and every closed
--- loop has a CLOSE REASON (`max_iterations`/`until_met`/`expired`/`stopped`/
--- `failed`/`finished`/`self_paced`). They are never folded into one
--- `completed`/`success` flag.
---
--- Live vs history-only is explicit: `input.live` is true only when the caller
--- passed a live loop snapshot (from `pi.loop.list`). A history-only loop can
--- never be `running`, so a round record left `running` by a closed editor is
--- reported as `interrupted` with `stale = true` — never as a live round.

local Present = require("pi.loop_present")

local M = {}

---@alias pi.LoopPhase "running"|"waiting"|"paused"|"closed"|"unknown"
---@alias pi.LoopRoundOutcome "running"|"completed"|"failed"|"aborted"|"interrupted"

---@class pi.LoopViewRound
---@field loop_id string
---@field iteration integer
---@field index integer Position in `view.rounds` (1 = most recent)
---@field status pi.LoopRoundOutcome Outcome of this round
---@field status_label string Display label for `status`
---@field title string
---@field settled boolean True when the round has an outcome (not running)
---@field stale boolean True for a record still marked running with no live owner
---@field synthetic boolean True when built from a live snapshot, not from the ledger
---@field session_id? string
---@field session_file? string
---@field can_open boolean True when a read-only viewer can open this round
---@field workspace? string
---@field model? string
---@field thinking_level? string
---@field started_at? integer Wall-clock ms
---@field ended_at? integer Wall-clock ms (`settled_at` in the ledger)
---@field duration_ms? integer
---@field duration? string Display form of `duration_ms`
---@field headline? string
---@field excerpt? string
---@field error? string
---@field usage? table
---@field backfilled? boolean

---@class pi.LoopViewCounts
---@field rounds integer Rounds projected into `rounds`
---@field events integer Events projected into `events`
---@field rounds_dropped integer Rounds the ledger cap dropped
---@field events_dropped integer Events the ledger cap dropped
---@field truncated boolean True when anything was dropped (bytes, rounds or events)

---@class pi.LoopView
---@field loop_id string
---@field title string
---@field prompt string Full prompt text (the task detail shows this verbatim)
---@field phase pi.LoopPhase
---@field phase_label string
---@field is_active boolean True only for a live loop whose round is running
---@field live boolean True when a live snapshot was supplied
---@field closed boolean
---@field close_reason? string
---@field close_reason_label? string
---@field closed_at? integer
---@field context "reuse"|"fresh"
---@field pace "fixed"|"auto"
---@field interval_ms? integer
---@field cron? string
---@field tz? string
---@field max_iterations? integer
---@field until_marker? string
---@field iteration integer Iterations started so far
---@field created_at? integer
---@field started_at? integer
---@field expires_at? integer
---@field next_due_at? integer
---@field next_wall_ms? integer
---@field elapsed_ms integer (closed_at or now) - started_at, clamped at 0
---@field active_elapsed_ms? integer Live running elapsed computed with the matching wall/monotonic clock
---@field next_due_in_ms? integer Waiting countdown using the monotonic scheduler clock
---@field paused_reason? string
---@field consecutive_failures integer
---@field workspace? string
---@field model? string
---@field thinking_level? string
---@field current_round? pi.LoopViewRound The live round, only while `is_active`
---@field latest_round? pi.LoopViewRound Most recent round (`rounds[1]`)
---@field latest_event? table Most recent event, ascending `events` order
---@field rounds pi.LoopViewRound[] Newest first
---@field events table[] Chronological (ascending `at`)
---@field counts pi.LoopViewCounts
---@field truncated boolean Mirrors `counts.truncated`

-- ---------------------------------------------------------------------------
-- Small pure helpers
-- ---------------------------------------------------------------------------

---@param value any
---@return integer?
local function posint(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    if value ~= math.floor(value) then
        return nil
    end
    return value
end

---@param value any
---@return integer?
local function nonneg(value)
    local n = posint(value)
    if n == nil or n < 0 then
        return nil
    end
    return n
end

---@param value any
---@return string?
local function text(value)
    if type(value) ~= "string" or value == "" then
        return nil
    end
    return value
end

-- ---------------------------------------------------------------------------
-- Enumerations and labels (orthogonal axes)
-- ---------------------------------------------------------------------------

--- Normalize a round outcome. `running` is the only non-final value.
---@param status any
---@return pi.LoopRoundOutcome
function M.round_outcome(status)
    if status == "completed" or status == "failed" or status == "aborted" or status == "interrupted" then
        return status
    end
    if status == "finished" then
        return "completed"
    end
    return "running"
end

--- Normalize a loop close reason from the ledger/snapshot to the known set.
--- Unknown or missing values fall back to `"unknown"`.
---@param reason any
---@return string
function M.close_reason(reason)
    if reason == "max_iterations" or reason == "max" then
        return "max_iterations"
    end
    if reason == "until_met" or reason == "until" then
        return "until_met"
    end
    if reason == "expired" or reason == "expire" then
        return "expired"
    end
    if reason == "stopped" or reason == "stop" then
        return "stopped"
    end
    if reason == "failed" or reason == "error" then
        return "failed"
    end
    if reason == "self_paced" or reason == "self-pace" then
        return "self_paced"
    end
    if reason == "finished" or reason == "done" then
        return "finished"
    end
    if type(reason) == "string" and reason ~= "" then
        return reason
    end
    return "unknown"
end

--- Display label for a close reason.
---@param reason any
---@return string
function M.close_reason_label(reason)
    local normalized = M.close_reason(reason)
    if normalized == "max_iterations" then
        return "max iterations"
    end
    if normalized == "until_met" then
        return "until met"
    end
    if normalized == "self_paced" then
        return "self-paced stop"
    end
    if normalized == "finished" then
        return "finished"
    end
    return normalized
end

--- Phase of a loop: live snapshot state wins; a history-only loop is closed
--- when the ledger recorded a close, otherwise `unknown`.
---@param opts { state?: any, closed?: boolean, close_reason?: any, live?: boolean }
---@return pi.LoopPhase
function M.phase(opts)
    if type(opts) ~= "table" then
        return "unknown"
    end
    if opts.live == true then
        local state = opts.state
        if state == "running" then
            return "running"
        end
        if state == "waiting" then
            return "waiting"
        end
        if state == "paused" then
            return "paused"
        end
        return opts.closed == true and "closed" or "unknown"
    end
    if opts.closed == true then
        return "closed"
    end
    return "unknown"
end

--- Display label for a phase.
---@param phase any
---@return string
function M.phase_label(phase)
    if phase == "running" or phase == "waiting" or phase == "paused" then
        return phase
    end
    if phase == "closed" then
        return "closed"
    end
    return "unknown"
end

-- ---------------------------------------------------------------------------
-- Round descriptor
-- ---------------------------------------------------------------------------

--- True when a read-only viewer can open this round's transcript.
---@param round table?
---@return boolean
function M.can_open(round)
    if type(round) ~= "table" then
        return false
    end
    local file = round.session_file or round.round_session_file
    if type(file) == "string" and file ~= "" then
        return true
    end
    local id = round.session_id or round.round_session_id
    return type(id) == "string" and id ~= ""
end

--- Project one ledger round (or a snapshot-derived descriptor) to a view round.
---@param round table
---@param opts? { index?: integer, title?: string, live?: boolean, active_iteration?: integer, workspace?: string, model?: string, thinking_level?: string }
---@return pi.LoopViewRound
function M.round(round, opts)
    if type(round) ~= "table" then
        round = {}
    end
    opts = type(opts) == "table" and opts or {}
    local session_id = text(round.session_id) or text(round.round_session_id)
    local session_file = text(round.session_file) or text(round.round_session_file)
    local status = M.round_outcome(round.status)
    local settled = round.settled_at ~= nil or round.ended_at ~= nil or status ~= "running"
    local stale = false
    local synthetic = round.synthetic == true
    if status == "running" then
        local owns = opts.live == true and opts.active_iteration ~= nil and round.iteration == opts.active_iteration
        if not owns then
            -- A ledger record still marked running has no live owner (the editor
            -- closed mid-round, or the loop stopped): it can never be "running".
            status = "interrupted"
            stale = true
        end
    end
    local duration_ms = nonneg(round.duration_ms)
    if duration_ms == nil then
        local started = posint(round.started_at)
        local ended = posint(round.settled_at) or posint(round.ended_at)
        if started and ended and ended >= started then
            duration_ms = ended - started
        end
    end
    local descriptor = {
        loop_id = text(round.loop_id) or "",
        iteration = posint(round.iteration) or 0,
        index = posint(opts.index) or 1,
        status = status,
        status_label = Present.status_label(status),
        title = text(round.title) or text(opts.title) or "",
        settled = settled and status ~= "running",
        stale = stale,
        synthetic = synthetic,
        session_id = session_id,
        session_file = session_file,
        can_open = M.can_open(round),
        workspace = text(round.workspace) or text(opts.workspace),
        model = text(round.model) or text(opts.model),
        thinking_level = text(round.thinking_level) or text(opts.thinking_level),
        started_at = posint(round.started_at),
        ended_at = posint(round.settled_at) or posint(round.ended_at),
        duration_ms = duration_ms,
        duration = duration_ms and Present.format_duration(duration_ms) or nil,
        headline = text(round.headline),
        excerpt = text(round.excerpt),
        error = text(round.error),
        usage = type(round.usage) == "table" and round.usage or nil,
        backfilled = round.backfilled == true or nil,
    }
    return descriptor
end

-- ---------------------------------------------------------------------------
-- Task view
-- ---------------------------------------------------------------------------

---@param truncated table?
---@return pi.LoopViewCounts
local function copy_counts(truncated)
    local counts = {
        rounds = 0,
        events = 0,
        rounds_dropped = 0,
        events_dropped = 0,
        truncated = false,
    }
    if type(truncated) == "table" then
        counts.rounds_dropped = nonneg(truncated.rounds_dropped) or 0
        counts.events_dropped = nonneg(truncated.events_dropped) or 0
        counts.truncated = truncated.bytes == true or truncated.rounds == true or truncated.events == true
    end
    return counts
end

--- Build the unified task view for one loop.
---
--- `input` sources (all optional, mixed freely):
--- - `loop`: live snapshot from `pi.loop.list` (marks this view live)
--- - `meta`: folded `loop_meta` from the ledger
--- - `rounds`: folded rounds, newest first
--- - `events`: folded events, chronological
--- - `truncated`: the ledger's truncated flags
--- - `now`: wall-clock ms used for `elapsed_ms`
---@class pi.LoopViewOpts
---@field now? integer Wall-clock ms used for `elapsed_ms`
---@field wall_now? integer Live wall-clock ms (running elapsed / wall countdown)
---@field mono_now? integer Monotonic scheduler ms (monotonic countdown)
---@field title_width? integer
---@field max_events? integer
---@field include_events? boolean

---@param input table?
---@param opts? pi.LoopViewOpts
---@return pi.LoopView
function M.build(input, opts)
    input = type(input) == "table" and input or {}
    opts = type(opts) == "table" and opts or {}
    local live = input.live == true or type(input.loop) == "table"
    local snapshot = type(input.loop) == "table" and input.loop or nil
    local meta = type(input.meta) == "table" and input.meta or nil
    local loop_id = text(snapshot and snapshot.id) or text(meta and (meta.id or meta.loop_id)) or ""
    local prompt = text(snapshot and snapshot.prompt) or text(meta and meta.prompt) or ""
    local title_width = posint(opts.title_width) or 48

    local title = text(snapshot and snapshot.title) or text(meta and meta.title)
    if not title then
        title = present_title(prompt, title_width)
    end

    local context = (snapshot and snapshot.context) or (meta and meta.context)
    context = context == "fresh" and "fresh" or "reuse"
    local pace = (snapshot and snapshot.pace) or (meta and meta.pace)
    pace = pace == "auto" and "auto" or "fixed"

    local close_reason = text(meta and meta.close_reason) or text(snapshot and snapshot.close_reason)
    local closed_at = posint(meta and meta.closed_at) or posint(snapshot and snapshot.closed_at)
    local closed = (close_reason ~= nil) or (closed_at ~= nil) or (meta ~= nil and meta.state == "closed")

    local phase = M.phase({
        live = live,
        state = snapshot and snapshot.state,
        closed = closed,
        close_reason = close_reason,
    })
    local is_active = live and phase == "running"

    local iteration = posint(snapshot and snapshot.iterations) or posint(meta and meta.iterations) or 0
    local active_iteration = is_active and iteration or nil

    ---@type pi.LoopViewRound[]
    local rounds = {}
    local history_rounds = type(input.rounds) == "table" and input.rounds or {}
    for i = 1, #history_rounds do
        local entry = history_rounds[i]
        if type(entry) == "table" then
            rounds[#rounds + 1] = M.round(entry, {
                index = i,
                title = title,
                live = live,
                active_iteration = active_iteration,
                workspace = snapshot and snapshot.workspace,
                model = snapshot and snapshot.model,
                thinking_level = snapshot and snapshot.thinking_level,
            })
        end
    end

    -- A live running round the ledger has not recorded yet (queued write, or the
    -- journal is off) is projected from the snapshot, marked synthetic.
    local current_round = nil
    if is_active and snapshot then
        current_round = nil
        for _, candidate in ipairs(rounds) do
            if candidate.iteration == active_iteration then
                current_round = candidate
                break
            end
        end
        if not current_round then
            local snapshot_status = rawget(snapshot, "round_status")
            if snapshot_status == "running" or snapshot_status == nil then
                current_round = M.round({
                    loop_id = loop_id,
                    iteration = active_iteration,
                    status = "running",
                    title = title,
                    started_at = rawget(snapshot, "last_started_at"),
                    session_id = rawget(snapshot, "round_session_id"),
                    session_file = rawget(snapshot, "round_session_file"),
                    workspace = rawget(snapshot, "workspace"),
                    model = rawget(snapshot, "model"),
                    thinking_level = rawget(snapshot, "thinking_level"),
                    synthetic = true,
                }, {
                    index = 1,
                    title = title,
                    live = true,
                    active_iteration = active_iteration,
                })
                if current_round.status ~= "running" then
                    current_round = nil
                end
            end
        end
    end

    local counts = copy_counts(input.truncated)
    counts.rounds = #rounds

    local events = {}
    if opts.include_events ~= false and type(input.events) == "table" then
        for _, event in ipairs(input.events) do
            if type(event) == "table" then
                events[#events + 1] = event
            end
        end
        local max_events = posint(opts.max_events)
        if max_events and max_events > 0 and #events > max_events then
            local kept = {}
            local first = #events - max_events + 1
            for i = first, #events do
                kept[#kept + 1] = events[i]
            end
            events = kept
        end
    end
    counts.events = #events

    if iteration == 0 then
        for _, candidate in ipairs(rounds) do
            local it = posint(candidate.iteration) or 0
            if it > iteration then
                iteration = it
            end
        end
    end
    local created_at = posint(meta and meta.created_at) or posint(snapshot and snapshot.created_at)
    local started_at = created_at
    for _, candidate in ipairs(rounds) do
        if candidate.started_at and (started_at == nil or candidate.started_at < started_at) then
            started_at = candidate.started_at
        end
    end
    local now = posint(input.now)
    local wall_now = posint(opts.wall_now)
    local mono_now = posint(opts.mono_now) or now
    local elapsed_end = closed_at or wall_now or now
    local elapsed_ms = 0
    if started_at and elapsed_end and elapsed_end >= started_at then
        elapsed_ms = elapsed_end - started_at
    end

    local active_elapsed_ms = nil
    if is_active and snapshot then
        local round_started = current_round and posint(current_round.started_at)
        local mono_started = posint(rawget(snapshot, "last_started_at"))
        if current_round and current_round.synthetic then
            if mono_started and mono_now and mono_now >= mono_started then
                active_elapsed_ms = mono_now - mono_started
            end
        elseif round_started then
            local base = wall_now or now
            if base and base >= round_started then
                active_elapsed_ms = base - round_started
            end
        elseif mono_started and mono_now and mono_now >= mono_started then
            active_elapsed_ms = mono_now - mono_started
        end
    end
    local next_due_in_ms = nil
    if live and phase == "waiting" then
        local due_mono = posint(snapshot and snapshot.next_due_at)
        local due_wall = posint(snapshot and snapshot.next_wall_ms)
        if due_mono and mono_now then
            next_due_in_ms = math.max(0, due_mono - mono_now)
        elseif due_wall then
            local base = wall_now or now
            if base then
                next_due_in_ms = math.max(0, due_wall - base)
            end
        end
    end

    local latest_round = rounds[1]
    local view = {
        loop_id = loop_id,
        title = title,
        prompt = prompt,
        phase = phase,
        phase_label = M.phase_label(phase),
        is_active = is_active,
        live = live,
        closed = closed,
        close_reason = close_reason,
        close_reason_label = close_reason and M.close_reason_label(close_reason) or nil,
        closed_at = closed_at,
        context = context,
        pace = pace,
        interval_ms = nonneg(snapshot and snapshot.interval_ms) or nonneg(meta and meta.interval_ms),
        cron = text(snapshot and snapshot.cron) or text(meta and meta.cron),
        tz = text(snapshot and snapshot.tz) or text(meta and meta.tz),
        max_iterations = posint(snapshot and snapshot.max_iterations) or posint(meta and meta.max_iterations),
        until_marker = text(snapshot and snapshot.until_marker) or text(meta and meta.until_marker),
        iteration = iteration,
        created_at = created_at,
        started_at = started_at,
        expires_at = posint(snapshot and snapshot.expires_at) or posint(meta and meta.expires_at),
        next_due_at = live and posint(snapshot and snapshot.next_due_at) or nil,
        next_wall_ms = live and posint(snapshot and snapshot.next_wall_ms) or nil,
        elapsed_ms = elapsed_ms,
        active_elapsed_ms = active_elapsed_ms,
        next_due_in_ms = next_due_in_ms,
        paused_reason = text(snapshot and snapshot.paused_reason),
        consecutive_failures = nonneg(snapshot and snapshot.consecutive_failures) or 0,
        workspace = text(snapshot and snapshot.workspace) or text(meta and meta.workspace),
        model = text(snapshot and snapshot.model) or text(meta and meta.model),
        thinking_level = text(snapshot and snapshot.thinking_level) or text(meta and meta.thinking_level),
        current_round = current_round,
        latest_round = latest_round,
        latest_event = #events > 0 and events[#events] or nil,
        rounds = rounds,
        events = events,
        counts = counts,
        truncated = counts.truncated,
    }
    return view
end

--- Title fallback from the prompt, reusing the presentation helpers.
---@param prompt string
---@param width integer
---@return string
function present_title(prompt, width)
    local ok, value = pcall(Present.title_from_prompt, prompt, width)
    if ok and type(value) == "string" and value ~= "" then
        return value
    end
    return "Fresh loop"
end

--- Project every loop the caller knows about: live snapshots first (running,
--- then waiting, then paused), then closed/history-only loops newest first.
--- Pure: both arguments are plain tables.
---@param live table[]? Array of `pi.loop.list` snapshots
---@param history table? Folded ledger (`pi.loop.history`)
---@param opts? pi.LoopViewOpts
---@return pi.LoopView[]
function M.views(live, history, opts)
    opts = type(opts) == "table" and opts or {}
    local history_meta = type(history) == "table" and type(history.loops) == "table" and history.loops or {}
    local history_rounds = type(history) == "table" and type(history.rounds) == "table" and history.rounds or {}
    local history_events = type(history) == "table" and type(history.events) == "table" and history.events or {}
    local truncated = type(history) == "table" and history.truncated or nil

    ---@type pi.LoopView[]
    local out = {}
    ---@type table<string, boolean>
    local seen = {}
    for _, snapshot in ipairs(type(live) == "table" and live or {}) do
        if type(snapshot) == "table" then
            local id = text(snapshot.id) or ""
            if id ~= "" and not seen[id] then
                seen[id] = true
                out[#out + 1] = M.build({
                    live = true,
                    loop = snapshot,
                    meta = history_meta[id],
                    rounds = history_rounds[id],
                    events = history_events[id],
                    truncated = truncated,
                    now = opts.now,
                }, opts)
            end
        end
    end
    for id, meta in pairs(history_meta) do
        if type(id) == "string" and not seen[id] then
            out[#out + 1] = M.build({
                live = false,
                meta = meta,
                rounds = history_rounds[id],
                events = history_events[id],
                truncated = truncated,
                now = opts.now,
            }, opts)
        end
    end
    local rank = { running = 1, waiting = 2, paused = 3, closed = 4, unknown = 5 }
    table.sort(out, function(a, b)
        local ra, rb = rank[a.phase] or 6, rank[b.phase] or 6
        if ra ~= rb then
            return ra < rb
        end
        if a.phase == "closed" or a.phase == "unknown" then
            local ca, cb = a.closed_at or 0, b.closed_at or 0
            if ca ~= cb then
                return ca > cb
            end
        end
        local da, db = a.next_due_at or math.huge, b.next_due_at or math.huge
        if da ~= db then
            return da < db
        end
        return tostring(a.loop_id) < tostring(b.loop_id)
    end)
    return out
end

return M
