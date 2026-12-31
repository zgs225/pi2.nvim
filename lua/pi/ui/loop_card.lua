--- Loop task card projection for the chat history (pure, zero I/O).
---
--- One card per loop: a compact header (state dot, stable task title, phase
--- state, `R<n>/<max>`) plus the latest round's result summary; expanded, the
--- card lists one row per ledger round (outcome, round number, duration,
--- summary). Closed loops keep their card in place — an ended loop only
--- changes the card's fields, it never appends a new top-level line.
---
--- Everything is derived from the unified projection `pi.LoopView`
--- (`pi.loop_view`): the card never reads files, never schedules, keeps no
--- state between calls, and never uses an event's `message` text as the
--- model. `opts.event` supplies only the safe-degrade fallback when no view
--- exists (no session / unknown loop): title, iteration and a phase inferred
--- from the lifecycle `kind`.
---
--- Orthogonal axes are never folded: a round's `completed` outcome is a
--- round row (✓), while a closed loop's reason (`max_iterations`, `stopped`,
--- `failed`, …) is a neutral label in the header — a max-iterations close
--- never paints a green success check, and a stopped loop whose round is
--- still running says so instead of pretending the round ended.
---
--- Highlights use only the fixed card groups (`PiLoopCardTitle`,
--- `PiLoopCardMeta`, `PiLoopCardResult`, `PiLoopCardError`, `PiLoopCardWarn`,
--- `PiLoopCardMuted`); the groups are defined by the integration owner.

local Ansi = require("pi.ui.chat.ansi")
local Present = require("pi.loop_present")
local Text = require("pi.ui.chat.text")

local M = {}

--- Fixed highlight groups used by cards. Never add groups here; the shared
--- highlight owner defines them in `pi.ui.highlights`.
M.HL = {
    title = "PiLoopCardTitle",
    meta = "PiLoopCardMeta",
    result = "PiLoopCardResult",
    error = "PiLoopCardError",
    warn = "PiLoopCardWarn",
    muted = "PiLoopCardMuted",
}

---@class pi.LoopCardSpan Byte range [start, end) with a highlight group.
---@field [1] integer Start byte column (0-based)
---@field [2] integer End byte column (exclusive)
---@field [3] string Highlight group

---@class pi.LoopCardRow One physical buffer row of a loop card.
---@field text string
---@field spans pi.LoopCardSpan[]

---@class pi.LoopCardOptions
---@field expanded? boolean Expanded lists one row per round
---@field now? integer Wall-clock ms for running elapsed/countdown
---@field width? integer Total display width (default 78)
---@field max_rounds? integer Expanded round-row cap (default 20)
---@field event? table Lifecycle event, only for the no-view fallback

-- ---------------------------------------------------------------------------
-- Small pure helpers
-- ---------------------------------------------------------------------------

--- Single-line, ANSI-free, control-free text.
---@param value any
---@return string
local function clean(value)
    if type(value) ~= "string" then
        return ""
    end
    return (Ansi.strip(value):gsub("[\r\n]+", " "):gsub("%s+$", ""))
end

--- Summary text without raw Markdown markers (links, code spans, emphasis).
---@param value any
---@return string
local function clean_inline(value)
    if type(value) ~= "string" or value == "" then
        return ""
    end
    local ok, out = pcall(Present.clean_inline, value)
    if ok and type(out) == "string" then
        return clean(out)
    end
    return clean(value)
end

--- Truncate a one-line summary to a bounded display width.
---@param text string
---@param max_width integer
---@return string
local function truncate(text, max_width)
    if text == "" then
        return ""
    end
    local ok, out = pcall(Present.truncate_width, text, max_width, "…")
    if ok and type(out) == "string" then
        return out
    end
    return text
end

---@param value any
---@return integer
local function int_or(value, fallback)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        return fallback
    end
    return math.floor(value)
end

--- Append one wrapped block: `lead` segments render on the first physical
--- line, `body` segments are hard-wrapped after the lead with continuation
--- lines indented to the lead's display width. `wrap` preserves every byte,
--- so highlight spans stay exact across wrap points.
---@param rows pi.LoopCardRow[]
---@param lead [string, string?][] Lead segments (text, hl)
---@param body [string, string?][] Body segments (text, hl)
---@param width integer Total display width available for one row
local function push_block(rows, lead, body, width)
    local lead_text = ""
    local lead_spans = {} ---@type pi.LoopCardSpan[]
    for _, seg in ipairs(lead) do
        if seg[2] and seg[1] ~= "" then
            lead_spans[#lead_spans + 1] = { #lead_text, #lead_text + #seg[1], seg[2] }
        end
        lead_text = lead_text .. seg[1]
    end
    local lead_w = vim.fn.strdisplaywidth(lead_text)

    local body_text = ""
    local body_spans = {} ---@type pi.LoopCardSpan[]
    for _, seg in ipairs(body) do
        if seg[2] and seg[1] ~= "" then
            body_spans[#body_spans + 1] = { #body_text, #body_text + #seg[1], seg[2] }
        end
        body_text = body_text .. seg[1]
    end

    if body_text == "" then
        local spans = {}
        for _, s in ipairs(lead_spans) do
            spans[#spans + 1] = { s[1], s[2], s[3] }
        end
        rows[#rows + 1] = { text = lead_text, spans = spans }
        return
    end

    local body_w = width - lead_w - 1
    local chunks = body_w >= 4 and Text.wrap(body_text, body_w) or { body_text }
    for i, chunk in ipairs(chunks) do
        local offset = 0
        for j = 1, i - 1 do
            offset = offset + #chunks[j]
        end
        local chunk_end = offset + #chunk
        local base = i == 1 and lead_text or string.rep(" ", lead_w)
        local spans = {} ---@type pi.LoopCardSpan[]
        if i == 1 then
            for _, s in ipairs(lead_spans) do
                spans[#spans + 1] = { s[1], s[2], s[3] }
            end
        end
        for _, s in ipairs(body_spans) do
            local a, b = math.max(s[1], offset), math.min(s[2], chunk_end)
            if a < b then
                spans[#spans + 1] = { #base + a - offset, #base + b - offset, s[3] }
            end
        end
        rows[#rows + 1] = { text = base .. chunk, spans = spans }
    end
end

--- Append one plain (unwrapped) row with a single highlight span.
---@param rows pi.LoopCardRow[]
---@param text string
---@param hl string?
local function push_simple(rows, text, hl)
    local spans = {}
    if hl and text ~= "" then
        spans[1] = { 0, #text, hl }
    end
    rows[#rows + 1] = { text = text, spans = spans }
end

-- ---------------------------------------------------------------------------
-- Fallback view (no projection data)
-- ---------------------------------------------------------------------------

---@param event table
---@return table minimal view-like table for the no-view fallback
local function fallback_view(event)
    local kind = type(event.kind) == "string" and event.kind or ""
    local phase = "unknown"
    local close_reason = nil
    if kind == "started" or kind == "resumed" or kind == "run_now" or kind == "round_started" then
        phase = "running"
    elseif kind == "paused" then
        phase = "paused"
    elseif kind == "round_finished" or kind == "round_failed" or kind == "round_aborted" then
        phase = "running"
    elseif kind == "finished" or kind == "finished_after_stop" then
        phase, close_reason = "closed", "finished"
    elseif kind == "until_met" then
        phase, close_reason = "closed", "until_met"
    elseif kind == "max_iterations" then
        phase, close_reason = "closed", "max_iterations"
    elseif kind == "expired" then
        phase, close_reason = "closed", "expired"
    elseif kind == "stopped" or kind == "aborted_after_stop" then
        phase, close_reason = "closed", "stopped"
    elseif kind == "failed_after_stop" then
        phase, close_reason = "closed", "failed"
    elseif kind == "failed" then
        phase = "closed"
    end
    local close_label = nil
    if close_reason then
        local ok, label = pcall(function()
            return require("pi.loop_view").close_reason_label(close_reason)
        end)
        close_label = ok and type(label) == "string" and label or close_reason
    end
    return {
        loop_id = type(event.loop_id) == "string" and event.loop_id or "",
        title = type(event.title) == "string" and event.title or "",
        phase = phase,
        phase_label = phase,
        closed = phase == "closed",
        close_reason = close_reason,
        close_reason_label = close_label,
        is_active = phase == "running",
        iteration = int_or(event.iteration, 0),
        rounds = {},
        counts = { rounds = 0, events = 0, rounds_dropped = 0, events_dropped = 0, truncated = false },
        truncated = false,
        _fallback = true,
    }
end

-- ---------------------------------------------------------------------------
-- Header and result rows
-- ---------------------------------------------------------------------------

---@param view table
---@param now integer
---@return string dot, string dot_hl, string state_text
local function header_state(view, now)
    local failures = int_or(view.consecutive_failures, 0)
    if view.is_active then
        local elapsed_ms = tonumber(view.active_elapsed_ms)
        if elapsed_ms and elapsed_ms >= 0 then
            return "●", M.HL.title, "running " .. Present.format_duration(elapsed_ms)
        end
        local started = view.current_round and view.current_round.started_at
        if started and now > 0 and now >= started then
            return "●", M.HL.title, "running " .. Present.format_duration(now - started)
        end
        return "●", M.HL.title, "running"
    end
    if view.phase == "waiting" then
        local remaining = tonumber(view.next_due_in_ms)
        if remaining ~= nil then
            if remaining <= 0 then
                return "○", M.HL.meta, "waiting due now"
            end
            return "○", M.HL.meta, "waiting · next in " .. Present.format_duration(remaining)
        end
        local due = view.next_due_at or view.next_wall_ms
        if due and now > 0 then
            if due <= now then
                return "○", M.HL.meta, "waiting due now"
            end
            return "○", M.HL.meta, "waiting · next in " .. Present.format_duration(due - now)
        end
        return "○", M.HL.meta, "waiting"
    end
    if view.phase == "paused" then
        local reason = clean(view.paused_reason)
        return "⏸", M.HL.meta, reason ~= "" and ("paused (" .. reason .. ")") or "paused"
    end
    if view.phase == "closed" then
        if view.close_reason == "failed" or failures > 0 then
            return "✗", M.HL.error, "closed · " .. (view.close_reason_label or "failed")
        end
        return "■", M.HL.muted, "closed · " .. (view.close_reason_label or "closed")
    end
    if failures > 0 then
        return "✗", M.HL.error, "failing"
    end
    return "◌", M.HL.muted, "unknown"
end

---@param view table
---@param now integer
---@param width integer
---@param rows pi.LoopCardRow[]
local function header_row(view, now, width, rows)
    local dot, dot_hl, state_text = header_state(view, now)
    local title = clean_inline(view.title or "")
    if title == "" then
        title = "fresh loop"
    end
    local iter = int_or(view.iteration, 0)
    local iter_text = "R" .. iter
    if type(view.max_iterations) == "number" and view.max_iterations > 0 then
        iter_text = string.format("R%d/%d", iter, view.max_iterations)
    end
    push_block(rows, {
        { dot, dot_hl },
        { " ", nil },
    }, {
        { title, M.HL.title },
        { " · ", M.HL.meta },
        { state_text .. " · " .. iter_text, M.HL.meta },
    }, width)
end

--- One round's outcome glyph, highlight, label and summary detail.
---@param round table
---@param now integer
---@return string glyph, string glyph_hl, string label, string detail, string? detail_hl
local function round_outcome(round, now)
    local detail = ""
    local detail_hl = nil
    if round.status == "running" then
        local started = int_or(round.started_at, 0)
        local label = "running"
        if started > 0 and now > 0 and now >= started then
            label = "running " .. Present.format_duration(now - started)
        end
        return "↻", M.HL.result, label, "", nil
    end
    if round.status == "completed" then
        local label = round.duration and ("finished in " .. clean(round.duration)) or "finished"
        detail = clean_inline(round.headline or round.excerpt or "")
        return "✓", M.HL.result, label, detail, M.HL.result
    end
    if round.status == "failed" then
        local label = round.duration and ("failed after " .. clean(round.duration)) or "failed"
        detail = clean_inline(round.error or round.headline or round.excerpt or "")
        return "✗", M.HL.error, label, detail, M.HL.error
    end
    if round.status == "aborted" then
        local label = round.duration and ("aborted after " .. clean(round.duration)) or "aborted"
        detail = clean_inline(round.error or round.headline or round.excerpt or "")
        return "⚠", M.HL.warn, label, detail, detail ~= "" and M.HL.warn or nil
    end
    if round.status == "interrupted" then
        local label = round.duration and ("interrupted after " .. clean(round.duration)) or "interrupted"
        detail = clean_inline(round.error or round.headline or round.excerpt or "")
        return "⚠", M.HL.warn, label, detail, detail ~= "" and M.HL.warn or nil
    end
    return "·", M.HL.muted, clean(round.status_label) ~= "" and clean(round.status_label) or "unknown", "", nil
end

--- Latest-result summary row (second card line): current (running) round
--- first, otherwise the most recent ledger round.
---@param view table
---@param now integer
---@param width integer
---@return pi.LoopCardRow[]? rows
local function result_rows(view, now, width)
    local round = view.current_round or view.latest_round
    if type(round) ~= "table" then
        return nil
    end
    local glyph, glyph_hl, label, detail, detail_hl = round_outcome(round, now)
    local body = {} ---@type [string, string?][]
    local summary = truncate(detail, 120)
    if summary ~= "" then
        body[1] = { (round.status == "failed" and " " or " — ") .. summary, detail_hl }
    end
    local rows = {} ---@type pi.LoopCardRow[]
    push_block(rows, {
        { "  ", nil },
        { glyph, glyph_hl },
        { " " .. label, glyph_hl },
    }, body, width)
    return rows
end

--- All round rows for the expanded card.
---@param view table
---@param now integer
---@param width integer
---@param max_rounds integer
---@return pi.LoopCardRow[]
local function round_rows(view, now, width, max_rounds)
    local rows = {} ---@type pi.LoopCardRow[]
    local shown = 0
    for _, round in ipairs(type(view.rounds) == "table" and view.rounds or {}) do
        if type(round) == "table" and shown < max_rounds then
            local glyph, glyph_hl, label, detail, detail_hl = round_outcome(round, now)
            local body = {} ---@type [string, string?][]
            local summary = truncate(detail, 120)
            if summary ~= "" then
                body[1] = { (round.status == "failed" and " " or " — ") .. summary, detail_hl }
            end
            push_block(rows, {
                { "  ", nil },
                { glyph, glyph_hl },
                { (" R%d %s"):format(int_or(round.iteration, 0), label), glyph_hl },
            }, body, width)
            shown = shown + 1
        end
    end
    return rows
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Whether the latest-result round (`current_round`, else `latest_round`)
--- is already covered by the expanded round list: it appears among the
--- first `max_rounds` table entries of `view.rounds` (the same window
--- `round_rows` renders). Matched by object identity, with an
--- iteration+status fallback for a copied round descriptor.
---@param view table
---@param max_rounds integer
---@return boolean
local function result_round_is_visible(view, max_rounds)
    local target = view.current_round or view.latest_round
    if type(target) ~= "table" then
        return false
    end
    local rounds = type(view.rounds) == "table" and view.rounds or {}
    local target_iteration = int_or(target.iteration, 0)
    local shown = 0
    for _, candidate in ipairs(rounds) do
        if type(candidate) == "table" then
            if shown >= max_rounds then
                break
            end
            shown = shown + 1
            if candidate == target then
                return true
            end
            if
                target_iteration > 0
                and int_or(candidate.iteration, 0) == target_iteration
                and candidate.status == target.status
            then
                return true
            end
        end
    end
    return false
end

--- True when a stopped loop's latest ledger round has no settled outcome: the
--- round keeps running in the background and settles later.
---@param view table
---@return boolean
function M.round_continues_in_background(view)
    if type(view) ~= "table" or view.closed ~= true or view.close_reason ~= "stopped" then
        return false
    end
    local round = view.latest_round
    if type(round) ~= "table" then
        return false
    end
    return round.status == "interrupted" and round.stale == true and round.settled ~= true
end

--- Project a loop view into the card's physical rows.
--- Pure: reads only `view` and `opts`; nothing is scheduled, read or written.
---@param view table|nil pi.LoopView (or nil + `opts.event` for the fallback)
---@param opts? pi.LoopCardOptions
---@return pi.LoopCardRow[]
function M.render(view, opts)
    opts = type(opts) == "table" and opts or {}
    if type(view) ~= "table" then
        view = fallback_view(type(opts.event) == "table" and opts.event or {})
    end
    local now = int_or(opts.now, 0)
    local width = math.max(20, int_or(opts.width, 78))
    local max_rounds = math.max(1, int_or(opts.max_rounds, 20))
    local expanded = opts.expanded == true

    local rows = {} ---@type pi.LoopCardRow[]
    header_row(view, now, width, rows)

    local background = M.round_continues_in_background(view)
    if background then
        push_simple(rows, "  ⚠ stopped — round continues in background", M.HL.warn)
    else
        -- Skip the standalone result row when it would only repeat other
        -- card content:
        --   * expanded + result round already in the round list below; or
        --   * active running round: the header already shows "running
        --     <elapsed>" (running carries no detail), so `↻ running …`
        --     would duplicate it. A non-active running round keeps its
        --     row, since the header does not show running then.
        local result_round = view.current_round or view.latest_round
        local covered = expanded and result_round_is_visible(view, max_rounds)
        local running_covered = view.is_active == true
            and type(result_round) == "table"
            and result_round.status == "running"
        if not covered and not running_covered then
            local result = result_rows(view, now, width)
            if result then
                for _, row in ipairs(result) do
                    rows[#rows + 1] = row
                end
            end
        end
    end

    local rounds = type(view.rounds) == "table" and view.rounds or {}
    local counts = type(view.counts) == "table" and view.counts or {}
    if expanded then
        local extra = round_rows(view, now, width, max_rounds)
        for _, row in ipairs(extra) do
            rows[#rows + 1] = row
        end
        if #rounds > max_rounds then
            push_simple(rows, string.format("  … +%d more rounds", #rounds - max_rounds), M.HL.muted)
        end
    end

    local notes = {} ---@type string[]
    local total = int_or(counts.rounds, #rounds)
    if expanded then
        notes[#notes + 1] = "▾ <CR> collapse"
    elseif total > 0 then
        notes[#notes + 1] = string.format("▸ %d round%s · <CR> expand", total, total == 1 and "" or "s")
    end
    if view.truncated == true or counts.truncated == true then
        notes[#notes + 1] = "ledger truncated"
    end
    if #notes > 0 then
        push_simple(rows, "  " .. table.concat(notes, " · "), M.HL.muted)
    end
    return rows
end

return M
