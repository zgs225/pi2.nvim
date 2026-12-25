--- Configurable status line at the bottom of the prompt buffer.
--- Composed of named components arranged in left/center/right groups.
--- Renders padding virt_lines above the status to pin it to the window bottom.

--- Component function: receives state, returns either:
---   string, string?             — single chunk (text, optional hl)
---   table of {text, hl?, soft?} — multi-chunk: per-chunk highlights; a
---                                 soft chunk (third field true) is
---                                 decorative — dropped first when space is
---                                 tight (used e.g. by the model
---                                 component's provider suffix)
---   nil                         — hidden (component not rendered)
---@alias pi.StatusLineChunk { [1]: string, [2]: string?, [3]: boolean?, [4]: boolean? }
---@alias pi.StatusLineComponentFn fun(state: pi.StatusLineState): string|pi.StatusLineChunk[]|nil, string|nil

--- Display model for the busy (spinner) component, pushed by ChatHistory.
---@class pi.StatusLineBusy
---@field frame string Current spinner frame
---@field text string Status text (e.g. "Working…")
---@field elapsed string Pre-formatted elapsed time (" 12s", "" under 1s)
---@field thinking boolean Whether the model is currently thinking
---@field tools integer? Number of concurrent tool calls still running from 2 on (nil for 0/1 — a lone tool stays unannotated; the suffix renders only at >= 2)

---@class pi.StatusLineState
---@field model_id string?
---@field model_provider string? Provider of the current model
---@field model_ambiguity_suffix string? Provider disambiguation suffix (e.g. "@anthropic" or "@anthropic:host") for the statusline model component; non-nil only when the same model id is served by several providers/endpoints. Set asynchronously after update_state by the session manager
---@field model_context_window integer?
---@field model_reasoning boolean
---@field thinking_level string?
---@field context_tokens integer?
---@field total_input integer
---@field total_output integer
---@field total_cache_read integer
---@field total_cache_write integer
---@field total_cost number
---@field auto_compaction boolean
---@field extensions table<string, string> Extension status values set via setStatus
---@field busy pi.StatusLineBusy? Busy/spinner display model (nil = idle)
---@field abort_hint string? Transient "press <Esc> again to abort" hint
---@field aborted_notice string? Transient "Aborted" confirmation
---@field queue_count integer Number of pending (steer/follow-up) queue entries
---@field loop_summary pi.LoopSummary? Timed-loop summary for the loop statusline component (`nil` = no loops)
---@field goal_summary pi.GoalSummary? Session-goal summary for the goal statusline component (`nil` = no goal)
---@field compaction_budget pi.CompactionBudget? Distance to pi's automatic compaction threshold (nil = unknown). Shape: `{ window, reserve, keep, threshold, pathological, enabled, invalid? }` — only threshold/enabled/pathological/invalid change the countdown

---@class pi.StatusLine
---@field _buf integer
---@field _tab pi.TabId
---@field _win_fn fun(): integer?
---@field _extmark_id integer?
---@field _virt_line_count integer
---@field _state pi.StatusLineState
---@field _compaction_budget_key string Cheap identity of the last budget pushed (skip a re-render when unchanged)
local StatusLine = {}
StatusLine.__index = StatusLine

local Config = require("pi.config")
local Attention = require("pi.attention")
local StatusDisplay = require("pi.status_display")

local ns = vim.api.nvim_create_namespace("pi-statusline")

-- Helpers

--- Format token count for display (e.g. 200000 -> "200k").
--- Shared with the :PiSessionStats dashboard.
local format_tokens = require("pi.stats").format_tokens

--- Get the text area width (excluding signcolumn, foldcolumn, number column).
---@param win integer
---@return integer
local function text_area_width(win)
    local info = vim.fn.getwininfo(win)
    if info and info[1] then
        return info[1].width - info[1].textoff
    end
    return vim.api.nvim_win_get_width(win)
end

--- Get status line config for a built-in component.
---@param name pi.StatusLineBuiltinName
---@return table
local function component_config(name)
    local components = ((Config.options.statusline or {}).components or {})
    local cfg = components[name]
    return type(cfg) == "table" and cfg or {}
end

--- Identity of the budget fields the countdown renders.
--- The push happens on every get_state response and after every compaction,
--- so an unchanged budget must not re-render the status line.
---@param budget pi.CompactionBudget?
---@return string
local function budget_key(budget)
    if type(budget) ~= "table" then
        return ""
    end
    return table.concat({
        tostring(budget.threshold),
        tostring(budget.keep),
        tostring(budget.enabled),
        tostring(budget.pathological),
        tostring(budget.invalid),
    }, "|")
end

--- Distance to pi's automatic compaction threshold, as the trailing text of the
--- auto-compaction marker (`󰏗 37k`, `󰏗 now`).
---
--- Returns nil unless the component's `countdown` asks for it (`true`, or
--- `"near"` once the context is within `near` percent of the threshold), pi's
--- compaction is on, and a budget with a live occupancy was pushed.
--- `threshold <= tokens` means pi compacts at its next check point — before
--- the next request, between tool turns within a run, or at the end of a
--- run — rather than interrupting on the spot, so no negative number is
--- ever shown. The two "the number cannot be computed" states are never
--- hidden by `near`: they are the reason it is missing.
---@param cfg pi.StatusLineCompactionConfig Compaction component config
---@param state pi.StatusLineState
---@return string? text
---@return string? hl
local function countdown_text(cfg, state)
    local mode = cfg.countdown
    if not mode then
        return nil
    end
    local budget = state.compaction_budget
    if type(budget) ~= "table" or budget.enabled == false then
        return nil
    end
    if budget.pathological then
        -- keep >= threshold: nothing is cuttable, so the distance would read
        -- as a number that never shrinks (pi #12076).
        return "!", "PiStatusLineError"
    end
    if budget.invalid then
        -- The manager warns with the offending path; the marker only says the
        -- distance is unknown.
        return "?", "PiStatusLineError"
    end
    local threshold = tonumber(budget.threshold)
    if not threshold or threshold <= 0 then
        return nil
    end
    local tokens = tonumber(state.context_tokens)
    if not tokens then
        return nil
    end
    if mode == "near" then
        local near = tonumber(cfg.near) or 80
        if tokens / threshold * 100 < near then
            return nil
        end
    end
    local remaining = threshold - tokens
    if remaining <= 0 then
        return "now"
    end
    return format_tokens(remaining)
end

--- Normalize a component return value into chunks.
---@param result string|pi.StatusLineChunk[]|nil
---@param hl string?
---@return pi.StatusLineChunk[]?
local function normalize_chunks(result, hl)
    if result == nil then
        return nil
    end
    if type(result) == "table" then
        return result
    end
    return { { result, hl } }
end

--- Prefix a built-in component's first chunk with its configured icon.
--- `attention` renders its own glyph: which one depends on whether the pending
--- requests are on screen or minimized, so it cannot be a prefix added afterwards.
---@param name pi.StatusLineBuiltinName
---@param chunks pi.StatusLineChunk[]
---@return pi.StatusLineChunk[]
local function prepend_icon(name, chunks)
    if name == "thinking" or name == "attention" then
        return chunks
    end
    local icon = component_config(name).icon
    if type(icon) ~= "string" or icon == "" or #chunks == 0 then
        return chunks
    end
    local first = chunks[1][1]
    chunks[1] = { first == "" and icon or (icon .. " " .. first), chunks[1][2], chunks[1][3] }
    return chunks
end

-- Built-in Components

---@type table<string, pi.StatusLineComponentFn>
local builtin = {}

--- ↑3.8k ↓58k
function builtin.tokens(state)
    local parts = {}
    if state.total_input > 0 then
        parts[#parts + 1] = "↑" .. format_tokens(state.total_input)
    end
    if state.total_output > 0 then
        parts[#parts + 1] = "↓" .. format_tokens(state.total_output)
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, " ")
end

--- R7.2M W416k
function builtin.cache(state)
    local parts = {}
    if state.total_cache_read > 0 then
        parts[#parts + 1] = "R" .. format_tokens(state.total_cache_read)
    end
    if state.total_cache_write > 0 then
        parts[#parts + 1] = "W" .. format_tokens(state.total_cache_write)
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, " ")
end

--- $7.665
function builtin.cost(state)
    if state.total_cost <= 0 then
        return nil
    end
    local cfg = component_config("cost")
    local text = string.format("$%.3f", state.total_cost)
    if cfg.error and state.total_cost >= cfg.error then
        return text, "PiStatusLineError"
    elseif cfg.warn and state.total_cost >= cfg.warn then
        return text, "PiStatusLineWarning"
    end
    return text
end

--- 63.9%/200k — or ?/200k when the context is unknown: nothing has been
--- reported yet, or the last compaction has no response after it (see
--- `StatusLine:clear_context`), the same reading the pi TUI's footer and
--- `:PiSessionStats` show.
---
--- Deliberately text-free: the distance to pi's automatic compaction threshold
--- lives on the `compaction` marker (`statusline.components.compaction.countdown`),
--- so this component keeps its width in every mode.
function builtin.context(state)
    if not state.model_context_window or state.model_context_window <= 0 then
        return nil
    end
    local cfg = component_config("context")
    local total = format_tokens(state.model_context_window)
    if not state.context_tokens then
        return "?/" .. total
    end
    local pct = (state.context_tokens / state.model_context_window) * 100
    local text = string.format("%.1f%%/%s", pct, total)
    if cfg.error and pct > cfg.error then
        return text, "PiStatusLineError"
    elseif cfg.warn and pct > cfg.warn then
        return text, "PiStatusLineWarning"
    end
    return text
end

--- 󰏗 — auto-compaction enabled (hidden when disabled), followed by the
--- distance to pi's automatic compaction threshold when
--- `statusline.components.compaction.countdown` asks for it: `󰏗 37k` (always),
--- `󰏗 now` at/over the threshold, `󰏗 !` / `󰏗 ?` for an unusable budget.
--- Uses the same glyph as the compaction summary label (`labels.compaction`),
--- so the status marker and the history blocks share one icon.
function builtin.compaction(state)
    if not state.auto_compaction then
        return nil
    end
    local text, hl = countdown_text(component_config("compaction"), state)
    local glyph = Config.options.labels.compaction
    if not text then
        return glyph
    end
    -- One chunk: the glyph and its distance are one reading, and the error
    -- states (`!`, `?`) belong to the marker that lost its number.
    return glyph .. " " .. text, hl
end

--- 󰵚 / 󰵚 2 — or 󰆆 when every pending request was minimized
---@param tab pi.TabId
---@return pi.StatusLineComponentFn
local function attention_component(tab)
    return function(_)
        local count = Attention.count(tab)
        if count <= 0 then
            return nil
        end

        local cfg = component_config("attention")
        if cfg.counter == true then
            return tostring(count), "PiStatusLineAttention"
        end

        if cfg.icon == false then
            return tostring(count), "PiStatusLineAttention"
        end

        -- A minimized request is still blocking the model, but nothing will pop
        -- it back up: the glyph says "waiting for an answer" (the sessions
        -- row's question bubble) instead of "something you have not opened".
        local icon = cfg.icon
        if type(icon) ~= "string" then
            icon = "󰵚"
        end
        if Attention.hidden_count(tab) >= count and type(cfg.hidden_icon) == "string" and cfg.hidden_icon ~= "" then
            icon = cfg.hidden_icon
        end
        return icon, "PiStatusLineAttention"
    end
end

--- claude-opus-4-6 — or "claude-opus-4-6@anthropic" when the provider
--- component config is "always", or when the model id is ambiguous across
--- providers/endpoints (default "ambiguous" mode). The suffix is attached to
--- the id without a space and is a soft chunk: on narrow windows it is dropped
--- before the model id or any other component is truncated.
function builtin.model(state)
    if not state.model_id then
        return nil
    end
    local cfg = component_config("model")
    local mode = cfg.provider
    if mode == "always" and state.model_provider then
        local suffix = StatusDisplay.provider_suffix(state.model_provider)
        if suffix then
            return {
                { state.model_id, nil },
                { suffix, nil, true },
            }
        end
    end
    if (mode == "ambiguous" or mode == nil) and state.model_ambiguity_suffix then
        return {
            { state.model_id, nil },
            { state.model_ambiguity_suffix, nil, true },
        }
    end
    return state.model_id
end

--- Busy spinner (⠋ Working… 12s · Thinking · 2 tools) for the center group.
--- The transient abort rows take priority over the spinner: the "Aborted"
--- confirmation outranks the armed "press <Esc> again" hint, which outranks
--- the busy spinner. Idle (all three nil) hides the component.
function builtin.spinner(state)
    if state.aborted_notice then
        return state.aborted_notice, "PiAborted"
    end
    if state.abort_hint then
        return state.abort_hint, "PiAbortHint"
    end
    local busy = state.busy
    if not busy then
        return nil
    end
    local chunks = { { busy.frame .. "  " .. busy.text, "PiBusy" } }
    if busy.elapsed and busy.elapsed ~= "" then
        chunks[#chunks + 1] = { busy.elapsed, "PiBusyTime" }
    end
    if busy.thinking then
        chunks[#chunks + 1] = { " · " .. Config.options.labels.thinking, "PiThinking" }
    end
    -- Concurrent tool calls (design Q2): one extra chunk, only from N = 2 on.
    -- A single running tool is the normal case — annotating it would add noise
    -- and shift every existing N=1 status row.
    if busy.tools and busy.tools >= 2 then
        chunks[#chunks + 1] = { " · " .. busy.tools .. " tools", "PiBusyTime" }
    end
    return chunks
end

--- ⏵ 2  (pending steer/follow-up queue count)
function builtin.queue(state)
    if state.queue_count <= 0 then
        return nil
    end
    return tostring(state.queue_count), "PiPendingQueueLabel"
end

--- Finite non-negative integer helper for statusline summary counts.
---@param value any
---@return integer
local function loop_nonneg_int(value)
    local n = tonumber(value)
    if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
        return 0
    end
    return math.max(0, math.floor(n))
end

--- Monotonic clock in milliseconds (matching pi.loop's clock) for elapsed and
--- next-round readings. Returns nil if the runtime clock is unavailable.
---@return number?
local function monotonic_now_ms()
    local uv = vim.uv or vim.loop
    if type(uv) ~= "table" or type(uv.hrtime) ~= "function" then
        return nil
    end
    local ok, ns = pcall(uv.hrtime)
    if not ok or type(ns) ~= "number" then
        return nil
    end
    return ns / 1e6
end

--- Fixed clock format for a loop round's elapsed/remaining time:
--- `mm:ss` under an hour, `h:mm:ss` from one hour on.
---@param ms number?
---@return string?
local function loop_clock(ms)
    local n = tonumber(ms)
    if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
        return nil
    end
    local total = math.max(0, math.floor(n / 1000))
    local seconds = total % 60
    local minutes = math.floor(total / 60)
    if minutes >= 60 then
        return string.format("%d:%02d:%02d", math.floor(minutes / 60), minutes % 60, seconds)
    end
    return string.format("%02d:%02d", minutes, seconds)
end

--- Human status word for a round/loop status, reusing the loop presenter when
--- available and falling back to the raw normalized status.
---@param status any
---@return string
local function loop_status_text(status)
    local raw = type(status) == "string" and status ~= "" and status or "running"
    local ok, Present = pcall(require, "pi.loop_present")
    if ok and type(Present) == "table" and type(Present.status_label) == "function" then
        local ok_label, label = pcall(Present.status_label, raw)
        if ok_label and type(label) == "string" and label ~= "" then
            return label
        end
    end
    if raw == "completed" then
        return "finished"
    end
    return raw
end

--- Fixed highlight group for a loop round outcome.
---@param status any
---@return string
local function loop_round_hl(status)
    if status == "completed" or status == "finished" then
        return "PiLoopRoundSuccess"
    end
    if status == "failed" then
        return "PiLoopRoundFailed"
    end
    if status == "aborted" then
        return "PiLoopRoundAborted"
    end
    if status == "interrupted" then
        return "PiLoopRoundInterrupted"
    end
    if status == "paused" then
        return "PiLoopCardWarn"
    end
    if status == "waiting" then
        return "PiLoopCardMeta"
    end
    return "PiLoopRoundRunning"
end

--- Timed-loop summary: one running fresh round shows its fixed task title,
--- round N/M, status and elapsed time (`⏵ Deploy watch · R2/5 · running 03:12`);
--- waiting loops show their next-round countdown; paused loops say `paused`;
--- several active loops collapse into a compact count breakdown
--- (`↻ 2 active · 1 running · 1 waiting`). Closed loops never contribute.
--- Hidden without active loops. Only fixed `PiLoopCard*` / `PiLoopRound*`
--- highlight groups are used.
function builtin.loop(state)
    local summary = state.loop_summary
    if type(summary) ~= "table" then
        return nil
    end
    ---@cast summary table<string, any>
    local running = loop_nonneg_int(summary.running)
    local waiting = loop_nonneg_int(summary.waiting)
    local paused = loop_nonneg_int(summary.paused)
    local counts_total = running + waiting + paused
    local active_round = type(summary.active_round) == "table" and summary.active_round or nil
    -- Closed loops never occupy the active summary (a ledger snapshot may
    -- carry only closed records in `total`/`closed`).
    if counts_total <= 0 and active_round == nil then
        if summary.closed == true or summary.state == "closed" then
            return nil
        end
        counts_total = loop_nonneg_int(summary.total)
    end
    local active_total = counts_total
    if active_total <= 0 and active_round == nil then
        return nil
    end
    local now = type(summary.now_ms) == "number" and summary.now_ms
        or (type(summary.now) == "number" and summary.now or monotonic_now_ms())
    if active_round then
        local status = type(active_round.status) == "string" and active_round.status ~= "" and active_round.status
            or "running"
        local label = loop_status_text(status)
        local iteration = loop_nonneg_int(active_round.iteration)
        if active_round.iteration == nil then
            iteration = loop_nonneg_int(summary.iteration)
        end
        local max_iterations = tonumber(active_round.max_iterations)
            or tonumber(summary.max_iterations)
            or tonumber(summary.max_rounds)
        local round_text = "R" .. tostring(iteration)
        if max_iterations and max_iterations > 0 then
            round_text = round_text .. "/" .. tostring(math.floor(max_iterations))
        end
        local started_at = tonumber(active_round.started_at)
        local elapsed = nil
        if started_at and now then
            elapsed = loop_clock(math.max(0, now - started_at))
        end
        local title = type(active_round.title) == "string"
                and vim.trim(active_round.title) ~= ""
                and vim.trim(active_round.title)
            or (type(summary.title) == "string" and vim.trim(summary.title) ~= "" and vim.trim(summary.title) or nil)
        local glyph = status == "paused" and "⏸" or "⏵"
        local status_part = label .. (elapsed and (" " .. elapsed) or "")
        local text
        if title then
            text = glyph .. " " .. title .. " · " .. round_text .. " · " .. status_part
        elseif elapsed then
            text = glyph .. " " .. round_text .. " · " .. status_part
        else
            text = glyph .. " " .. round_text .. " " .. status_part
        end
        return text, loop_round_hl(status)
    end
    local glyph = tostring(Config.options.labels.loop_message or "")
    if paused > 0 and running == 0 and waiting == 0 then
        return "⏸ " .. tostring(paused) .. " paused", "PiLoopCardWarn"
    end
    local next_due_at = tonumber(summary.next_due_at)
    local remaining = (next_due_at and now) and (next_due_at - now) or nil
    local next_text = remaining and ("next " .. (loop_clock(math.max(0, remaining)) or "00:00")) or nil
    if active_total == 1 and waiting == 1 and running == 0 and paused == 0 then
        local text = glyph .. " 1 active · waiting"
        if next_text then
            text = text .. " · " .. next_text
        end
        return text, "PiLoopCardMeta"
    end
    local parts = { tostring(active_total) .. " active" }
    if running > 0 then
        parts[#parts + 1] = tostring(running) .. " running"
    end
    if waiting > 0 then
        parts[#parts + 1] = tostring(waiting) .. " waiting"
    end
    if paused > 0 then
        parts[#parts + 1] = tostring(paused) .. " paused"
    end
    local text = glyph .. " " .. table.concat(parts, " · ")
    if running > 0 then
        return text, "PiLoopRoundRunning"
    end
    return text, "PiLoopCardMeta"
end

--- Session-goal summary: `◎ 3/100` (or `◎ 3` when the budget is unlimited),
--- `◎ 3/100 ⏸` paused (with a short `budget_hit` suffix when present, e.g.
--- `◎ 3/100 ⏸ tokens`), `◎ done` achieved, or `◎ blocked`. Hidden without a goal.
function builtin.goal(state)
    local summary = state.goal_summary
    if type(summary) ~= "table" then
        return nil
    end
    local info = summary --[[@as table]]
    local status = info.status
    if type(status) ~= "string" or status == "" then
        return nil
    end
    local glyph = tostring(Config.options.labels.goal_message or "◎")
    local turns_used = tonumber(info.turns_used) or 0
    local max_turns = tonumber(info.max_turns) or 0
    local turns_text = tostring(turns_used)
    if max_turns > 0 then
        turns_text = turns_text .. "/" .. tostring(max_turns)
    end
    if status == "active" then
        return glyph .. " " .. turns_text, "PiGoalStatus"
    elseif status == "paused" then
        local text = glyph .. " " .. turns_text .. " ⏸"
        if type(info.budget_hit) == "string" then
            local dimension = vim.trim(info.budget_hit:gsub("[%s%z\1-\31]+", " "))
            if dimension ~= "" then
                text = text .. " " .. dimension
            end
        end
        return text, "PiGoalStatusPaused"
    elseif status == "achieved" then
        return glyph .. " done", "PiGoalAchieved"
    elseif status == "blocked" then
        return glyph .. " blocked", "PiGoalBlocked"
    end
    return nil
end

--- off / minimal / low / medium / high / xhigh / max
function builtin.thinking(state)
    if not state.model_reasoning or not state.thinking_level or state.thinking_level == "" then
        return nil
    end
    return StatusDisplay.thinking(state.thinking_level)
end

-- StatusLine

---@return pi.StatusLineState
local function new_state()
    return {
        model_id = nil,
        model_provider = nil,
        model_ambiguity_suffix = nil,
        model_context_window = nil,
        model_reasoning = false,
        thinking_level = nil,
        context_tokens = nil,
        total_input = 0,
        total_output = 0,
        total_cache_read = 0,
        total_cache_write = 0,
        total_cost = 0,
        auto_compaction = false,
        extensions = {},
        busy = nil,
        abort_hint = nil,
        aborted_notice = nil,
        queue_count = 0,
        loop_summary = nil,
        goal_summary = nil,
        compaction_budget = nil,
    }
end

---@param buf integer
---@param tab pi.TabId
---@param win_fn fun(): integer?
---@return pi.StatusLine
function StatusLine.new(buf, tab, win_fn)
    local self = setmetatable({}, StatusLine)
    self._buf = buf
    self._tab = tab
    self._win_fn = win_fn
    self._extmark_id = nil
    self._virt_line_count = 0
    self._state = new_state()
    self._compaction_budget_key = ""
    self:render()
    return self
end

--- Number of virt_lines currently rendered (padding + status).
--- Used by Prompt:resize() to subtract padding from visual line count.
---@return integer
function StatusLine:virt_line_count()
    return self._virt_line_count
end

--- Update model, thinking level, auto-compaction from get_state response.
---@param data table
function StatusLine:update_state(data)
    local s = self._state
    local model = data.model
    if model then
        s.model_id = model.id
        s.model_provider = model.provider
        s.model_context_window = model.contextWindow
        s.model_reasoning = model.reasoning == true
    else
        s.model_id = nil
        s.model_provider = nil
        s.model_context_window = nil
        s.model_reasoning = false
    end
    -- The ambiguity suffix belongs to the previous get_state model; it is
    -- re-pushed (or cleared) by the session manager once the model list is
    -- reconciled with the new model.
    s.model_ambiguity_suffix = nil
    s.thinking_level = data.thinkingLevel
    if data.autoCompactionEnabled ~= nil then
        s.auto_compaction = data.autoCompactionEnabled
    end
    self:render()
end

--- Set or clear the provider disambiguation suffix for the current model.
--- Pushed by the session manager once the backend model list arrives. The
--- push is keyed by provider/id so a suffix computed for a previous model
--- (list fetch in flight while the model switched) is silently dropped.
---@param provider string
---@param id string
---@param suffix string?
function StatusLine:set_model_ambiguity_for(provider, id, suffix)
    if self._state.model_provider ~= provider or self._state.model_id ~= id then
        return
    end
    self._state.model_ambiguity_suffix = suffix
    self:render()
end

--- Accumulate usage from one assistant message.
--- Token totals (input, output, cache, cost) are summed across all calls.
--- context_tokens is overwritten (not accumulated) — the latest message's
--- total is the best estimate of current context window usage
--- (matches TUI's calculateContextTokens).
--- Skips messages with zero input (aborted/errored before reaching the model).
---@param usage table
function StatusLine:add_usage(usage)
    if not usage or (usage.input or 0) <= 0 then
        return
    end
    local s = self._state
    s.total_input = s.total_input + (usage.input or 0)
    s.total_output = s.total_output + (usage.output or 0)
    s.total_cache_read = s.total_cache_read + (usage.cacheRead or 0)
    s.total_cache_write = s.total_cache_write + (usage.cacheWrite or 0)
    local cost = type(usage.cost) == "table" and (usage.cost.total or 0) or 0
    s.total_cost = s.total_cost + cost
    -- Overwrite: latest message is the best context window estimate
    s.context_tokens = (usage.input or 0) + (usage.output or 0) + (usage.cacheRead or 0) + (usage.cacheWrite or 0)
    self:render()
end

--- Drop the context-window reading, keeping the accumulated totals.
---
--- An assistant usage describes the prompt it answered, so after a compaction
--- the retained tail's usage is the PRE-compaction occupancy, and reading it as
--- the current context would show the number the compaction just freed. pi has
--- the same rule (`getContextUsage`: usage is only trusted from an assistant
--- that responded after the latest compaction) and reports an unknown context
--- until the next response; the component renders that as `?/200k`.
function StatusLine:clear_context()
    if self._state.context_tokens == nil then
        return
    end
    self._state.context_tokens = nil
    self:render()
end

--- Reset all usage stats (new session / clear).
function StatusLine:reset_usage()
    local s = self._state
    s.context_tokens = nil
    s.total_input = 0
    s.total_output = 0
    s.total_cache_read = 0
    s.total_cache_write = 0
    s.total_cost = 0
    self:render()
end

--- Set or clear an extension status value.
--- Called when an extension sends setStatus via extension_ui_request.
---@param key string
---@param value string? nil to clear
function StatusLine:set_extension_status(key, value)
    self._state.extensions[key] = value
    self:render()
end

--- Current value of an extension status key (nil when unset).
---@param key string
---@return string?
function StatusLine:extension_status(key)
    return self._state.extensions[key]
end

--- Update the busy (spinner) display model; nil hides the spinner.
---@param busy pi.StatusLineBusy?
function StatusLine:set_busy(busy)
    self._state.busy = busy
    self:render()
end

--- Show the "press <Esc> again to abort" hint (center group).
---@param text string
function StatusLine:set_abort_hint(text)
    self._state.abort_hint = text
    self:render()
end

--- Hide the abort hint.
function StatusLine:clear_abort_hint()
    if self._state.abort_hint == nil then
        return
    end
    self._state.abort_hint = nil
    self:render()
end

--- Show the transient "Aborted" confirmation (center group).
---@param text string
function StatusLine:set_aborted_notice(text)
    self._state.aborted_notice = text
    self:render()
end

--- Hide the aborted confirmation.
function StatusLine:clear_aborted_notice()
    if self._state.aborted_notice == nil then
        return
    end
    self._state.aborted_notice = nil
    self:render()
end

--- Update the pending queue count shown by the queue component.
---@param count integer
function StatusLine:set_queue_count(count)
    self._state.queue_count = count
    self:render()
end

--- Whether two loop summaries carry the same displayed fields.
---@param a pi.LoopSummary?
---@param b pi.LoopSummary?
---@return boolean
local function loop_summary_equal(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    ---@cast a table<string, any>
    ---@cast b table<string, any>
    local function active_round_equal(x, y)
        if x == y then
            return true
        end
        if type(x) ~= "table" or type(y) ~= "table" then
            return false
        end
        return x.iteration == y.iteration
            and x.status == y.status
            and x.started_at == y.started_at
            and x.title == y.title
            and x.max_iterations == y.max_iterations
    end
    return a.total == b.total
        and a.waiting == b.waiting
        and a.running == b.running
        and a.paused == b.paused
        and a.next_due_at == b.next_due_at
        and a.max_iterations == b.max_iterations
        and a.closed == b.closed
        and active_round_equal(a.active_round, b.active_round)
end

--- Set or clear the timed-loop summary shown by the loop component.
---@param summary pi.LoopSummary?
function StatusLine:set_loop_summary(summary)
    if loop_summary_equal(self._state.loop_summary, summary) then
        self._state.loop_summary = summary
        return
    end
    self._state.loop_summary = summary
    self:render()
end

--- Whether two goal summaries carry the same displayed fields.
---@param a pi.GoalSummary?
---@param b pi.GoalSummary?
---@return boolean
local function goal_summary_equal(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    local ta = a --[[@as table]]
    local tb = b --[[@as table]]
    if
        ta.status ~= tb.status
        or ta.turns_used ~= tb.turns_used
        or ta.max_turns ~= tb.max_turns
        or ta.paused_reason ~= tb.paused_reason
    then
        return false
    end
    -- `budget_hit` is optional and may not exist yet on one side: compare it
    -- only when either summary carries the field (forward-compatible).
    if (ta.budget_hit ~= nil or tb.budget_hit ~= nil) and ta.budget_hit ~= tb.budget_hit then
        return false
    end
    return true
end

--- Set or clear the session-goal summary shown by the goal component.
---@param summary pi.GoalSummary?
function StatusLine:set_goal_summary(summary)
    if goal_summary_equal(self._state.goal_summary, summary) then
        self._state.goal_summary = summary
        return
    end
    self._state.goal_summary = summary
    self:render()
end

--- Set (or clear) the distance to pi's automatic compaction threshold.
--- Pushed on every get_state response and after every compaction, so an
--- unchanged budget must not re-render the status line.
---@param budget pi.CompactionBudget?
function StatusLine:set_compaction_budget(budget)
    self._state.compaction_budget = budget
    local key = budget_key(budget)
    if key == self._compaction_budget_key then
        return
    end
    self._compaction_budget_key = key
    self:render()
end

--- Try to resolve a layout item as a component function.
--- Functions: call directly.
--- Strings: look up in built-in table.
--- Returns nil if the item is a literal separator string.
---@param item any
---@param tab pi.TabId
---@return pi.StatusLineComponentFn?, pi.StatusLineBuiltinName?
local function resolve_component(item, tab)
    local t = type(item)
    if t == "function" then
        return item, nil
    elseif item == "attention" then
        return attention_component(tab), "attention"
    elseif t == "string" and builtin[item] then
        return builtin[item], item
    end
    return nil, nil
end

--- Evaluate a layout array and return chunks (text + hl pairs).
--- Items are built-in names, custom component functions, or literal
--- separator strings. Separators only render between two visible
--- components. When a hidden component merges two separator groups, the
--- last separator before the next visible component is used.
---
--- Components may return:
---   string, string?       — single chunk (text, optional hl)
---   table of {text, hl}   — multi-chunk (detected when first return is a table)
---   nil                   — hidden
---@param items any[]
---@param state pi.StatusLineState
---@param tab pi.TabId
---@return pi.StatusLineChunk[] chunks  list of {text, hl, soft?, sep?}
---@return integer width  total display width
local function eval_side(items, state, tab)
    -- First pass: evaluate all items into a flat list of tagged entries.
    -- Components produce one or more chunks; separators produce a literal.
    ---@type { kind: "component"|"separator", chunks: pi.StatusLineChunk[]? }[]
    local entries = {}
    for _, item in ipairs(items) do
        local fn, builtin_name = resolve_component(item, tab)
        if fn then
            local result, hl = fn(state)
            local chunks = normalize_chunks(result, hl)
            if chunks and builtin_name then
                chunks = prepend_icon(builtin_name, chunks)
            end
            entries[#entries + 1] = { kind = "component", chunks = chunks }
        elseif type(item) == "string" then
            entries[#entries + 1] = { kind = "separator", chunks = { { item } } }
        end
    end

    -- Second pass: collect visible components with separators between them.
    -- Separators only render between two visible components.
    -- When components are hidden, buffer separators and use the last group.
    ---@type pi.StatusLineChunk[]
    local chunks = {}
    local total_width = 0
    local has_prev = false -- a visible component exists before current position
    local pending_seps = {} -- buffered separator texts since last visible component

    for _, entry in ipairs(entries) do
        if entry.kind == "component" then
            if entry.chunks then
                -- Emit separators between this and the previous visible component
                if has_prev then
                    if #pending_seps > 0 then
                        for _, sep in ipairs(pending_seps) do
                            chunks[#chunks + 1] = { sep, "PiStatusLine", nil, true }
                            total_width = total_width + vim.fn.strdisplaywidth(sep)
                        end
                    else
                        -- No explicit separator — default single space
                        chunks[#chunks + 1] = { " ", "PiStatusLine", nil, true }
                        total_width = total_width + 1
                    end
                end
                pending_seps = {}
                for _, chunk in ipairs(entry.chunks) do
                    chunks[#chunks + 1] = { chunk[1], chunk[2] or "PiStatusLine", chunk[3] }
                    total_width = total_width + vim.fn.strdisplaywidth(chunk[1])
                end
                has_prev = true
            else
                -- Hidden component — discard buffered separators
                pending_seps = {}
            end
        else
            -- Separator — buffer it
            if has_prev and entry.chunks then
                pending_seps[#pending_seps + 1] = entry.chunks[1][1]
            end
        end
    end
    -- Trailing separators after the last visible component are discarded.
    return chunks, total_width
end

--- Truncate a chunk list to at most `avail` display columns, keeping chunk
--- order and losing the least important content first:
---   1. separators that do not fit are skipped, never cut;
---   2. `soft` chunks (decorative, e.g. the model component's provider
---      suffix) are dropped entirely before anything else;
---   3. the first component chunk that does not fit is cut with an
---      ellipsis "…"; everything after it is dropped.
---@param chunks pi.StatusLineChunk[]
---@param avail integer
---@return pi.StatusLineChunk[] kept
---@return integer kept_width
local function truncate_chunks(chunks, avail)
    local ellipsis = "…"
    local ellipsis_width = vim.fn.strdisplaywidth(ellipsis)
    ---@type pi.StatusLineChunk[]
    local kept = {}
    local kept_width = 0
    local function emit(chunk, text)
        kept[#kept + 1] = { text, chunk[2] }
        kept_width = kept_width + vim.fn.strdisplaywidth(text)
    end
    -- Pass 1: hard chunks in order. Separators that do not fit are skipped;
    -- the first component chunk that does not fit is ellipsized and stops
    -- the pass.
    for _, chunk in ipairs(chunks) do
        if not chunk[3] then
            local cw = vim.fn.strdisplaywidth(chunk[1])
            if kept_width + cw <= avail then
                emit(chunk, chunk[1])
            elseif chunk[4] then
                -- Separator — skip rather than cut mid-text.
            else
                local remaining = avail - kept_width
                if remaining >= ellipsis_width then
                    -- Take `remaining - ellipsis_width` display columns.
                    -- strcharpart counts chars, not display width; shrink the
                    -- take until the cut + ellipsis actually fits, which
                    -- keeps CJK/emoji cuts honest.
                    local take = math.min(vim.fn.strchars(chunk[1]), remaining - ellipsis_width)
                    while
                        take > 0
                        and vim.fn.strdisplaywidth(vim.fn.strcharpart(chunk[1], 0, take)) + ellipsis_width
                            > remaining
                    do
                        take = take - 1
                    end
                    if take > 0 then
                        emit(chunk, vim.fn.strcharpart(chunk[1], 0, take) .. ellipsis)
                    else
                        emit(chunk, ellipsis)
                    end
                end
                break
            end
        end
    end
    -- Pass 2: soft chunks append greedily while they fit entirely (they are
    -- decorative; a partial one is worse than none).
    for _, chunk in ipairs(chunks) do
        if chunk[3] then
            local cw = vim.fn.strdisplaywidth(chunk[1])
            if kept_width + cw <= avail then
                emit(chunk, chunk[1])
            end
        end
    end
    return kept, kept_width
end

--- Re-render the status line extmark on the last line of the buffer.
function StatusLine:render()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end

    local win = self._win_fn()
    local width = win and text_area_width(win) or 80

    local sl_cfg = Config.options.statusline
    local layout = sl_cfg and sl_cfg.layout or {}
    local left_names = layout.left or { "context" }
    local center_names = layout.center or { "spinner" }
    local right_names = layout.right or { "model", " · ", "thinking" }

    local left_chunks, left_width = eval_side(left_names, self._state, self._tab)
    local center_chunks, center_width = eval_side(center_names, self._state, self._tab)
    local right_chunks, right_width = eval_side(right_names, self._state, self._tab)

    local right_margin = 1
    local min_gap = 2

    ---@type pi.StatusLineChunk[]
    local status_chunks
    if center_width > 0 then
        -- Canvas placement with center priority: the center group is
        -- positioned first; left and right are truncated into the regions
        -- remaining on either side of it.
        local cavail = math.max(0, width - 2 * min_gap)
        if center_width > cavail then
            center_chunks, center_width = truncate_chunks(center_chunks, cavail)
        end
        local center_start = math.max(0, math.floor((width - center_width) / 2))
        local center_end = center_start + center_width

        local lavail = math.max(0, center_start - min_gap)
        if left_width > lavail then
            left_chunks, left_width = truncate_chunks(left_chunks, lavail)
        end
        local ravail = math.max(0, width - right_margin - center_end - min_gap)
        if right_width > ravail then
            right_chunks, right_width = truncate_chunks(right_chunks, ravail)
        end

        status_chunks = {}
        for _, c in ipairs(left_chunks) do
            status_chunks[#status_chunks + 1] = c
        end
        status_chunks[#status_chunks + 1] = { string.rep(" ", math.max(0, center_start - left_width)), "" }
        for _, c in ipairs(center_chunks) do
            status_chunks[#status_chunks + 1] = c
        end
        local right_start = width - right_margin - right_width
        status_chunks[#status_chunks + 1] = { string.rep(" ", math.max(min_gap, right_start - center_end)), "" }
        for _, c in ipairs(right_chunks) do
            status_chunks[#status_chunks + 1] = c
        end
    else
        -- No center content: left/right layout (left has priority, the right
        -- group is truncated first when the window is too narrow).
        if left_width + min_gap + right_width + right_margin > width then
            local avail = width - left_width - min_gap - right_margin
            if avail > 0 then
                right_chunks, right_width = truncate_chunks(right_chunks, avail)
            else
                right_chunks = {}
                right_width = 0
            end
        end

        -- Assemble: left + padding + right
        local gap = math.max(min_gap, width - left_width - right_width - right_margin)
        status_chunks = {}
        for _, c in ipairs(left_chunks) do
            status_chunks[#status_chunks + 1] = c
        end
        status_chunks[#status_chunks + 1] = { string.rep(" ", gap), "" }
        for _, c in ipairs(right_chunks) do
            status_chunks[#status_chunks + 1] = c
        end
    end
    if #left_chunks == 0 and #center_chunks == 0 and #right_chunks == 0 then
        status_chunks = { { " ", "" } }
    end

    -- Build virt_lines: padding to pin status to the window bottom.
    -- Compute visual content height (with wrapping) by subtracting our own
    -- old virt_lines from the total reported by nvim_win_text_height.
    ---@type string[][][]
    local virt_lines = {}
    if win then
        local win_height = vim.api.nvim_win_get_height(win)
        local has_winbar = vim.wo[win].winbar ~= ""
        local text_rows = win_height - (has_winbar and 1 or 0)
        -- G22: nvim_win_text_height scans the whole buffer, and render() now
        -- runs on every spinner tick (~80ms) — a huge paste in the prompt
        -- would make each tick O(n). Visual height is always >= the buffer
        -- line count, so once lines fill the window the pad is provably 0
        -- and the scan is skipped.
        local pad_count = 0
        if vim.api.nvim_buf_line_count(self._buf) < text_rows - 1 then
            local visual_total = vim.api.nvim_win_text_height(win, {}).all
            local visual_content = visual_total - self._virt_line_count
            pad_count = math.max(0, text_rows - visual_content - 1)
        end
        for i = 1, pad_count do
            virt_lines[i] = { { " ", "" } }
        end
    end
    virt_lines[#virt_lines + 1] = status_chunks
    self._virt_line_count = #virt_lines

    -- virt_lines chunks accept only {text, hl} pairs; strip the internal
    -- soft/separator flags before handing the row to the extmark.
    for i, c in ipairs(status_chunks) do
        status_chunks[i] = { c[1], c[2] }
    end

    local last_line = vim.api.nvim_buf_line_count(self._buf) - 1
    if self._extmark_id then
        vim.api.nvim_buf_set_extmark(self._buf, ns, last_line, 0, {
            id = self._extmark_id,
            virt_lines = virt_lines,
        })
    else
        self._extmark_id = vim.api.nvim_buf_set_extmark(self._buf, ns, last_line, 0, {
            virt_lines = virt_lines,
        })
    end
end

function StatusLine:destroy()
    if self._extmark_id and self._buf and vim.api.nvim_buf_is_valid(self._buf) then
        pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, self._extmark_id)
        self._extmark_id = nil
    end
end

--- Internal component table, exposed for hermetic unit tests.
StatusLine._builtin = builtin

return StatusLine
