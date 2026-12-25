--- Session-scoped persistent goal state mirror and control API (`/goal`).
---
--- Pure Lua core module: no UI requires at load time and no startup I/O.
--- The backend extension persists goal state into session custom entries
--- (`pi2_goal_state` / `pi2_goal_digest`); the session event pipeline forwards
--- them to `M.on_entry`, which keeps a per-session mirror used by the statusline
--- summary, the Goal panel and the bundled loop integration. An achieved
--- goal's statusline summary is visually hidden once the next ordinary user
--- prompt is dispatched (`M.on_prompt_submitted`); the mirror itself is
--- unchanged. Runtime config
--- (`M.publish`) follows the ask/todo/title runtime-file pattern so live
--- `setup()` calls reach already-spawned RPC processes.

local M = {}

local Config = require("pi.config")
local uv = vim.uv or vim.loop

local DEFAULT_TURNS = 100
local DEFAULT_MAX_TOKENS = 0
local DEFAULT_MAX_COST = 0
local DEFAULT_MAX_WALL_MS = 0
local DEFAULT_NO_PROGRESS_LIMIT = 3
local DEFAULT_EVALUATOR_THINKING = "low"
local DEFAULT_EVALUATOR_MAX_CHARS = 20000
local DEFAULT_EVALUATOR_TIMEOUT_MS = 120000
local DEFAULT_VERIFY_TIMEOUT_MS = 120000
local DEFAULT_VERIFY_MAX_OUTPUT_BYTES = 8192
local DEFAULT_STOP_POLICY_TIMEOUT_MS = 30000
local DEFAULT_RESUME_POLICY = "recovered"
local DEFAULT_GOAL_GLYPH = "◎"

---@class pi.GoalEvaluatorUsage
---@field input_tokens integer
---@field output_tokens integer
---@field cost number

---@class pi.GoalTurnUsage Spend of every goal turn (assistant messages, not the evaluator)
---@field input_tokens integer
---@field output_tokens integer
---@field cache_read integer
---@field cache_write integer
---@field total_tokens integer input + output + cache read + cache write
---@field cost number

---@class pi.GoalVerdictRecord
---@field turn integer
---@field verdict "done"|"continue"|"blocked"
---@field reason string
---@field evidence string[]
---@field progress boolean
---@field next_step? string
---@field at number
---@field source? "evaluator"|"verify"
---@field evaluator_progress? boolean

---@class pi.GoalState
---@field v integer
---@field id string
---@field objective string
---@field done_when string
---@field verify string
---@field max_turns integer
---@field turns_used integer
---@field max_tokens integer `0` = unlimited
---@field max_cost number USD, `0` = unlimited
---@field max_wall_ms integer `0` = unlimited
---@field no_progress_streak integer
---@field evaluator_failures integer
---@field status "active"|"paused"|"achieved"|"blocked"
---@field paused_reason? string
---@field created_at integer
---@field updated_at integer
---@field last_verdict? pi.GoalVerdictRecord
---@field history pi.GoalVerdictRecord[]
---@field evaluator_usage pi.GoalEvaluatorUsage
---@field turn_usage pi.GoalTurnUsage
---@field wall_ms_used integer accumulated active milliseconds
---@field last_active_at integer epoch ms the active interval started at (`0` = not active)
---@field budget_hit? string Which budget stopped the goal (`"turns"`/`"tokens"`/`"cost"`/`"wall"`)

---@class pi.GoalSummary
---@field id string
---@field status string
---@field turns_used integer
---@field max_turns integer
---@field max_tokens integer
---@field max_cost number
---@field max_wall_ms integer
---@field paused_reason? string
---@field budget_hit? string
---@field objective string

---@class pi.GoalConfigRuntime
---@field enabled boolean
---@field default_turns integer
---@field max_tokens integer
---@field max_cost number
---@field max_wall_ms integer
---@field no_progress_limit integer
---@field evaluator { model: string|null, thinking_level: string }
---@field evaluator_max_chars integer
---@field evaluator_timeout_ms integer
---@field verify_timeout_ms integer
---@field verify_max_output_bytes integer

---@type table<pi.Session, pi.GoalState>
local goals = setmetatable({}, { __mode = "k" })

---@type table<pi.Session, table<string, boolean>>
local seen_turns = setmetatable({}, { __mode = "k" })

--- Monotonic per-session replacement epoch, bumped when a conversation
--- replacement starts (before the RPC request is sent). Every mirror write
--- stamps the current epoch so `on_conversation_replaced` can tell a stale
--- mirror from a digest that already arrived for the new conversation.
---@type table<pi.Session, integer>
local replace_epochs = setmetatable({}, { __mode = "k" })

--- Epoch at which `on_entry` last accepted a goal digest for the session.
---@type table<pi.Session, integer>
local mirror_stamps = setmetatable({}, { __mode = "k" })

--- Goal id whose achieved `◎ done` statusline summary the user has dismissed
--- by submitting the next ordinary prompt. Purely visual: the mirror, the Goal
--- panel and the loop integration keep the real achieved state. Cleared when
--- a new goal (or a non-achieved / cleared goal) arrives, on conversation
--- replacement and on session close.
---@type table<pi.Session, string>
local achieved_dismissed = setmetatable({}, { __mode = "k" })

--- Module generation; bumped by `_reset` so scheduled callbacks from an older
--- test lifetime become no-ops.
---@type integer
local generation = 0

---@type string?
local state_path_override = nil

--- Whether a runtime-config publish failure was already reported (warn once).
local publish_warned = false

---@param msg string
local function warn(msg)
    local ok, Notify = pcall(require, "pi.notify")
    if ok and type(Notify) == "table" and type(Notify.warn) == "function" then
        pcall(Notify.warn, msg)
    else
        pcall(vim.notify, msg, vim.log.levels.WARN)
    end
end

---@param text any
---@return string
local function sanitize_line(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (text:gsub("[\r\n]+", " "):gsub("[%z\1-\8\11\12\14-\31\127]", ""))
end

---@param value any
---@return any
local function deep_copy(value)
    if type(value) ~= "table" then
        return value
    end
    local copy = {}
    for k, v in pairs(value) do
        copy[deep_copy(k)] = deep_copy(v)
    end
    return copy
end

--- Compare two plain JSON-like values (nil/vim.NIL safe).
---@param a any
---@param b any
---@return boolean
local function values_equal(a, b)
    if a == b then
        return true
    end
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    for k, v in pairs(a) do
        if not values_equal(v, b[k]) then
            return false
        end
    end
    for k in pairs(b) do
        if a[k] == nil then
            return false
        end
    end
    return true
end

---@return pi.Session?
local function current_session()
    local ok, Sessions = pcall(require, "pi.sessions.manager")
    if not ok or type(Sessions) ~= "table" or type(Sessions.get) ~= "function" then
        return nil
    end
    local got, session = pcall(Sessions.get)
    if got and type(session) == "table" then
        return session
    end
    return nil
end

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

---@param value any
---@param min integer
---@param fallback integer
---@return integer
local function normalize_int(value, min, fallback)
    if
        type(value) == "number"
        and value == value
        and value > -math.huge
        and value < math.huge
        and value == math.floor(value)
        and value >= min
    then
        return math.floor(value)
    end
    return fallback
end

--- Coerce an optional turn budget to a finite non-negative integer.
---@param value any
---@return integer?
local function parse_budget(value)
    local n = tonumber(value)
    if not n or n ~= n or n < 0 or n == math.huge or n ~= math.floor(n) then
        return nil
    end
    return math.floor(n)
end

--- Coerce a fractional non-negative number (a USD budget may be fractional, so
--- `normalize_int` would reject every value).
---@param value any
---@param min number
---@param fallback number
---@return number
local function normalize_number(value, min, fallback)
    if type(value) == "number" and value == value and value > -math.huge and value < math.huge and value >= min then
        return value
    end
    return fallback
end

--- Trim a string option; non-strings become the empty string.
---@param value any
---@return string
local function normalize_string(value)
    if type(value) ~= "string" then
        return ""
    end
    return vim.trim(value)
end

--- `recovered` (default) or `auto`; anything else falls back to the default.
---@param value any
---@return string
local function normalize_resume_policy(value)
    if type(value) == "string" and vim.trim(value) == "auto" then
        return "auto"
    end
    return DEFAULT_RESUME_POLICY
end

--- Runtime file conveying the configured goal options to already-spawned RPC
--- processes, as JSON. The PID is part of the name because stdpath("run") is
--- per-user, not per-process.
---@return string
function M.state_path()
    if state_path_override then
        return state_path_override
    end
    return vim.fn.stdpath("run") .. "/pi2nvim-goal-config-" .. tostring(vim.fn.getpid())
end

--- Override the state file path (tests).
---@param path string?
function M._set_path(path)
    state_path_override = path
end

--- Write `content` to `path` atomically: a sibling temp file named with the
--- pid (`<path>.tmp.<pid>` plus a numeric suffix on collision), write loop,
--- close, rename; on every failure the temp file is unlinked and a single
--- warning is reported. Deliberately no fsync: rename already makes the swap
--- atomic for readers, and fsync on the pi.setup() publish path cost ~5-6 ms.
---@param path string
---@param content string
---@return boolean ok
---@return string? err
local function atomic_write(path, content)
    if type(uv.fs_open) ~= "function" or type(uv.fs_rename) ~= "function" then
        return false, "libuv filesystem API unavailable"
    end
    local pid = tostring(vim.fn.getpid())
    local tmp = nil
    local fd = nil
    local open_error = nil
    for attempt = 0, 99 do
        local candidate = path .. ".tmp." .. pid
        if attempt > 0 then
            candidate = candidate .. "." .. tostring(attempt)
        end
        local ok_open, opened, open_err, open_name = pcall(uv.fs_open, candidate, "wx", 384)
        if not ok_open then
            open_error = tostring(opened)
            break
        end
        if opened then
            tmp = candidate
            fd = opened
            break
        end
        open_error = tostring(open_err or open_name or "open failed")
        if not (open_name == "EEXIST" or (type(open_err) == "string" and open_err:find("EEXIST", 1, true))) then
            break
        end
    end
    if not fd or not tmp then
        return false, open_error or "open failed"
    end

    ---@param message string
    ---@return boolean ok
    ---@return string err
    local function fail(message)
        if fd ~= nil then
            pcall(uv.fs_close, fd)
            fd = nil
        end
        if tmp ~= nil then
            pcall(uv.fs_unlink, tmp)
            tmp = nil
        end
        return false, message
    end

    local offset = 0
    local length = #content
    while offset < length do
        local ok_write, written, write_err, write_name = pcall(uv.fs_write, fd, content, offset)
        if not ok_write or type(written) ~= "number" or written <= 0 then
            return fail(
                "write failed: " .. tostring(not ok_write and written or write_err or write_name or "short write")
            )
        end
        offset = offset + written
    end
    local ok_close, closed, close_err, close_name = pcall(uv.fs_close, fd)
    fd = nil
    if not ok_close or closed == nil or closed == false then
        return fail("close failed: " .. tostring(not ok_close and closed or close_err or close_name))
    end
    local ok_rename, renamed, rename_err, rename_name = pcall(uv.fs_rename, tmp, path)
    if not ok_rename or renamed ~= true then
        return fail("rename failed: " .. tostring(not ok_rename and renamed or rename_err or rename_name))
    end
    tmp = nil
    return true, nil
end

--- Publish the configured goal options for the extension. Always writes the
--- file: an explicit `enabled = false` must reach the extension so live
--- setup() calls disable the feature without a respawn. The write is atomic so
--- a concurrent backend `readConfig` never parses a truncated file.
---@param cfg pi.GoalConfig?
function M.publish(cfg)
    local path = M.state_path()
    cfg = type(cfg) == "table" and cfg or {}
    local evaluator = type(cfg.evaluator) == "table" and cfg.evaluator or {}
    local model = nil
    if type(evaluator.model) == "string" then
        local trimmed = vim.trim(evaluator.model)
        if trimmed ~= "" then
            model = trimmed
        end
    end
    local thinking = DEFAULT_EVALUATOR_THINKING
    if type(evaluator.thinking_level) == "string" then
        local trimmed = vim.trim(evaluator.thinking_level)
        if trimmed ~= "" then
            thinking = trimmed
        end
    end
    local payload = {
        enabled = cfg.enabled ~= false,
        default_turns = normalize_int(cfg.default_turns, 0, DEFAULT_TURNS),
        max_tokens = normalize_int(cfg.max_tokens, 0, DEFAULT_MAX_TOKENS),
        max_cost = normalize_number(cfg.max_cost, 0, DEFAULT_MAX_COST),
        max_wall_ms = normalize_int(cfg.max_wall_ms, 0, DEFAULT_MAX_WALL_MS),
        no_progress_limit = normalize_int(cfg.no_progress_limit, 0, DEFAULT_NO_PROGRESS_LIMIT),
        evaluator = {
            model = model or vim.NIL,
            thinking_level = thinking,
        },
        evaluator_max_chars = normalize_int(cfg.evaluator_max_chars, 1, DEFAULT_EVALUATOR_MAX_CHARS),
        evaluator_timeout_ms = normalize_int(cfg.evaluator_timeout_ms, 1, DEFAULT_EVALUATOR_TIMEOUT_MS),
        verify_timeout_ms = normalize_int(cfg.verify_timeout_ms, 1, DEFAULT_VERIFY_TIMEOUT_MS),
        verify_max_output_bytes = normalize_int(cfg.verify_max_output_bytes, 1, DEFAULT_VERIFY_MAX_OUTPUT_BYTES),
        stop_policy = {
            command = type(cfg.stop_policy) == "table" and normalize_string(cfg.stop_policy.command) or "",
            timeout_ms = normalize_int(
                type(cfg.stop_policy) == "table" and cfg.stop_policy.timeout_ms or nil,
                1,
                DEFAULT_STOP_POLICY_TIMEOUT_MS
            ),
        },
        resume_policy = normalize_resume_policy(cfg.resume_policy),
    }
    local ok, encoded = pcall(vim.json.encode, payload)
    if not ok or type(encoded) ~= "string" then
        return
    end
    local ok_write, err = atomic_write(path, encoded)
    if not ok_write and not publish_warned then
        publish_warned = true
        warn("Goal config publish failed: " .. tostring(err) .. " (" .. path .. ")")
    end
end

--- The published goal options, if the file exists (mirrors what the extension
--- sees). A JSON null model decodes to vim.NIL, dropped back to nil.
---@return pi.GoalConfigRuntime?
function M.published()
    local f = io.open(M.state_path(), "r")
    if not f then
        return nil
    end
    local content = f:read("*a") or ""
    f:close()
    local ok, decoded = pcall(vim.json.decode, content)
    if not ok or type(decoded) ~= "table" then
        return nil
    end
    local ev = type(decoded.evaluator) == "table" and decoded.evaluator or {}
    local model = nil
    if type(ev.model) == "string" and vim.trim(ev.model) ~= "" then
        model = vim.trim(ev.model)
    end
    local thinking = DEFAULT_EVALUATOR_THINKING
    if type(ev.thinking_level) == "string" and vim.trim(ev.thinking_level) ~= "" then
        thinking = vim.trim(ev.thinking_level)
    end
    return {
        enabled = decoded.enabled ~= false,
        default_turns = normalize_int(decoded.default_turns, 0, DEFAULT_TURNS),
        max_tokens = normalize_int(decoded.max_tokens, 0, DEFAULT_MAX_TOKENS),
        max_cost = normalize_number(decoded.max_cost, 0, DEFAULT_MAX_COST),
        max_wall_ms = normalize_int(decoded.max_wall_ms, 0, DEFAULT_MAX_WALL_MS),
        no_progress_limit = normalize_int(decoded.no_progress_limit, 0, DEFAULT_NO_PROGRESS_LIMIT),
        evaluator = { model = model, thinking_level = thinking },
        evaluator_max_chars = normalize_int(decoded.evaluator_max_chars, 1, DEFAULT_EVALUATOR_MAX_CHARS),
        evaluator_timeout_ms = normalize_int(decoded.evaluator_timeout_ms, 1, DEFAULT_EVALUATOR_TIMEOUT_MS),
        verify_timeout_ms = normalize_int(decoded.verify_timeout_ms, 1, DEFAULT_VERIFY_TIMEOUT_MS),
        verify_max_output_bytes = normalize_int(decoded.verify_max_output_bytes, 1, DEFAULT_VERIFY_MAX_OUTPUT_BYTES),
        stop_policy = {
            command = type(decoded.stop_policy) == "table" and normalize_string(decoded.stop_policy.command) or "",
            timeout_ms = normalize_int(
                type(decoded.stop_policy) == "table" and decoded.stop_policy.timeout_ms or nil,
                1,
                DEFAULT_STOP_POLICY_TIMEOUT_MS
            ),
        },
        resume_policy = normalize_resume_policy(decoded.resume_policy),
    }
end

--- Goal state mirrored for `session` (a deep copy, nil when none).
---@param session pi.Session?
---@return pi.GoalState?
function M.get(session)
    if type(session) ~= "table" then
        return nil
    end
    local goal = goals[session]
    if type(goal) ~= "table" then
        return nil
    end
    return deep_copy(goal)
end

--- Goal state for `session` or, when omitted, the current tab's session.
---@param session? pi.Session
---@return pi.GoalState?
function M.status(session)
    local target = session
    if target == nil then
        target = current_session()
    end
    return M.get(target)
end

--- Whether the session's goal is currently active.
---@param session? pi.Session
---@return boolean
function M.is_active(session)
    local goal = M.status(session)
    return goal ~= nil and goal.status == "active"
end

--- Goal state for `tab` (defaults to the current tab).
---@param tab? pi.TabId
---@return pi.GoalState?
function M.get_for_tab(tab)
    local target = tab
    if target == nil then
        local ok, value = pcall(vim.api.nvim_get_current_tabpage)
        if not ok then
            return nil
        end
        target = value
    end
    local ok, Sessions = pcall(require, "pi.sessions.manager")
    if not ok or type(Sessions) ~= "table" or type(Sessions.get_for_tab) ~= "function" then
        return nil
    end
    local got, session = pcall(Sessions.get_for_tab, target)
    if not got or type(session) ~= "table" then
        return nil
    end
    return M.get(session)
end

---@param value any
---@return boolean
local function is_nonneg_int(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        return false
    end
    return value >= 0 and value == math.floor(value)
end

---@param value any
---@return boolean
local function is_finite_nonneg_number(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        return false
    end
    return value >= 0
end

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value > -math.huge and value < math.huge
end

---@param value any
---@return boolean
local function is_array(value)
    if type(value) ~= "table" then
        return false
    end
    local count = 0
    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key ~= math.floor(key) then
            return false
        end
        count = count + 1
    end
    return #value == count
end

local GOAL_STATUSES = { active = true, paused = true, achieved = true, blocked = true }
local PAUSED_REASONS = {
    user = true,
    recovered = true,
    budget_exhausted = true,
    no_progress = true,
    evaluator_error = true,
    aborted = true,
    error = true,
}
local VERDICT_KINDS = { done = true, continue = true, blocked = true }
local VERDICT_SOURCES = { evaluator = true, verify = true }

--- Validate one persisted verdict record, mirroring the backend's
--- `isValidVerdictRecord` in `extensions/goal-core.ts` (including the optional
--- `source` / `evaluator_progress` fields added by the verify gate).
---@param record any
---@return boolean
local function validate_verdict(record)
    if type(record) ~= "table" then
        return false
    end
    if not is_nonneg_int(record.turn) then
        return false
    end
    if type(record.verdict) ~= "string" or not VERDICT_KINDS[record.verdict] then
        return false
    end
    if type(record.reason) ~= "string" then
        return false
    end
    if not is_array(record.evidence) then
        return false
    end
    for i = 1, #record.evidence do
        if type(record.evidence[i]) ~= "string" then
            return false
        end
    end
    if type(record.progress) ~= "boolean" then
        return false
    end
    if record.next_step ~= nil and type(record.next_step) ~= "string" then
        return false
    end
    if not is_finite_number(record.at) then
        return false
    end
    if record.source ~= nil then
        if type(record.source) ~= "string" or not VERDICT_SOURCES[record.source] then
            return false
        end
    end
    if record.evaluator_progress ~= nil and type(record.evaluator_progress) ~= "boolean" then
        return false
    end
    return true
end

--- Validate a mirrored goal state, mirroring the backend's `parseStoredGoal`
--- validation subset. Malformed entries must be ignored rather than clearing or
--- corrupting the mirror.
---@param goal any
---@return boolean
local function validate_goal(goal)
    if type(goal) ~= "table" or goal.v ~= 1 then
        return false
    end
    if type(goal.id) ~= "string" or vim.trim(goal.id) == "" then
        return false
    end
    if type(goal.objective) ~= "string" then
        return false
    end
    if type(goal.status) ~= "string" or not GOAL_STATUSES[goal.status] then
        return false
    end
    if
        not is_nonneg_int(goal.max_turns)
        or not is_nonneg_int(goal.turns_used)
        or not is_nonneg_int(goal.no_progress_streak)
        or not is_nonneg_int(goal.evaluator_failures)
    then
        return false
    end
    if not is_finite_number(goal.created_at) or not is_finite_number(goal.updated_at) then
        return false
    end
    if goal.done_when ~= nil and type(goal.done_when) ~= "string" then
        return false
    end
    if goal.verify ~= nil and type(goal.verify) ~= "string" then
        return false
    end
    if goal.paused_reason ~= nil then
        if type(goal.paused_reason) ~= "string" or not PAUSED_REASONS[goal.paused_reason] then
            return false
        end
    end
    if goal.history ~= nil then
        if not is_array(goal.history) then
            return false
        end
        for i = 1, #goal.history do
            if not validate_verdict(goal.history[i]) then
                return false
            end
        end
    end
    if goal.last_verdict ~= nil and not validate_verdict(goal.last_verdict) then
        return false
    end
    if goal.evaluator_usage ~= nil then
        if type(goal.evaluator_usage) ~= "table" then
            return false
        end
        if
            not is_finite_nonneg_number(goal.evaluator_usage.input_tokens)
            or not is_finite_nonneg_number(goal.evaluator_usage.output_tokens)
            or not is_finite_nonneg_number(goal.evaluator_usage.cost)
        then
            return false
        end
    end
    -- Budget/usage fields are optional (states persisted before they existed
    -- still mirror) but must be sane when present. `budget_hit` is only a
    -- label: an unknown value is dropped rather than rejecting the goal.
    for _, key in ipairs({ "max_tokens", "max_wall_ms", "wall_ms_used", "last_active_at" }) do
        if goal[key] ~= nil and not is_nonneg_int(goal[key]) then
            return false
        end
    end
    if goal.max_cost ~= nil and not is_finite_nonneg_number(goal.max_cost) then
        return false
    end
    if goal.turn_usage ~= nil then
        if type(goal.turn_usage) ~= "table" then
            return false
        end
        for _, key in ipairs({ "input_tokens", "output_tokens", "cache_read", "cache_write", "total_tokens", "cost" }) do
            if goal.turn_usage[key] ~= nil and not is_finite_nonneg_number(goal.turn_usage[key]) then
                return false
            end
        end
    end
    return true
end

local BUDGET_DIMENSIONS = { turns = true, tokens = true, cost = true, wall = true }

--- Drop an unrecognised `budget_hit` label from a mirrored goal in place.
---@param goal table
local function sanitize_budget_hit(goal)
    if goal ~= nil and goal.budget_hit ~= nil and not BUDGET_DIMENSIONS[goal.budget_hit] then
        goal.budget_hit = nil
    end
end

---@param value any
---@return boolean
local function looks_like_goal(value)
    if type(value) ~= "table" then
        return false
    end
    return value.v == 1
        or value.turns_used ~= nil
        or value.no_progress_streak ~= nil
        or (value.status ~= nil and value.objective ~= nil and value.max_turns ~= nil)
end

--- Compact statusline summary for a session or a goal table.
---@param session_or_goal pi.Session|pi.GoalState?
---@return pi.GoalSummary?
function M.summary(session_or_goal)
    local goal
    if session_or_goal == nil then
        goal = M.status()
    elseif type(session_or_goal) == "table" then
        if looks_like_goal(session_or_goal) then
            goal = session_or_goal
        else
            goal = M.get(session_or_goal --[[@as pi.Session]])
        end
    end
    if type(goal) ~= "table" or goal == vim.NIL then
        return nil
    end
    return {
        id = goal.id,
        status = goal.status,
        turns_used = normalize_int(goal.turns_used, 0, 0),
        max_turns = normalize_int(goal.max_turns, 0, 0),
        max_tokens = normalize_int(goal.max_tokens, 0, 0),
        max_cost = normalize_number(goal.max_cost, 0, 0),
        max_wall_ms = normalize_int(goal.max_wall_ms, 0, 0),
        paused_reason = goal.paused_reason,
        budget_hit = goal.budget_hit,
        objective = goal.objective,
    }
end

--- Sync chat summary, lazily-loaded panel and loop integration after a state
--- change. Must run in the main loop (called from `vim.schedule`).
---@param session pi.Session
---@param goal pi.GoalState?
local function sync_state_ui(session, goal)
    local chat = session and session.chat
    if chat and type(chat.set_goal_summary) == "function" then
        local summary = goal ~= nil and M.summary(goal) or nil
        if goal ~= nil and goal.status == "achieved" and achieved_dismissed[session] == goal.id then
            summary = nil
        end
        pcall(chat.set_goal_summary, chat, summary)
    end
    local ok, UI = pcall(require, "pi.ui.goal")
    if ok and type(UI) == "table" and type(UI.on_state_change) == "function" then
        pcall(UI.on_state_change, session, goal ~= nil and deep_copy(goal) or nil)
    end
    if package.loaded["pi.loop"] then
        local ok_loop, Loop = pcall(require, "pi.loop")
        if ok_loop and type(Loop) == "table" and type(Loop.on_goal_state_change) == "function" then
            pcall(Loop.on_goal_state_change, session)
        end
    end
end

--- Handle a backend custom entry (`pi2_goal_state` or `pi2_goal_digest`).
---@param session pi.Session
---@param entry table
function M.on_entry(session, entry)
    if type(session) ~= "table" or type(entry) ~= "table" then
        return
    end
    local custom_type = entry.customType
    if custom_type ~= "pi2_goal_state" and custom_type ~= "pi2_goal_digest" then
        return
    end
    local data = entry.data
    if type(data) ~= "table" or data.v ~= 1 then
        return
    end
    local raw_goal = data.goal
    local new_goal
    if raw_goal == nil or raw_goal == vim.NIL then
        new_goal = nil
    elseif type(raw_goal) == "table" and validate_goal(raw_goal) then
        new_goal = deep_copy(raw_goal)
        sanitize_budget_hit(new_goal)
    else
        -- Malformed goal entries are ignored (never clear or corrupt state).
        return
    end
    -- Any accepted digest (even an identical one) marks the mirror as current
    -- for this replacement epoch: a new-conversation digest that lands before
    -- `on_conversation_replaced` must survive it.
    mirror_stamps[session] = replace_epochs[session] or 0
    -- Keep an achieved-dismiss marker only while the same achieved goal id
    -- stays mirrored; a cleared, non-achieved or different-id goal drops it
    -- (before the equality early return, so an identical digest keeps a
    -- dismissed `◎ done` hidden instead of reviving it).
    if not (new_goal ~= nil and new_goal.status == "achieved" and achieved_dismissed[session] == new_goal.id) then
        achieved_dismissed[session] = nil
    end
    local old_goal = goals[session]
    if values_equal(old_goal, new_goal) then
        return
    end
    if new_goal == nil then
        goals[session] = nil
        seen_turns[session] = nil
    else
        goals[session] = new_goal
    end
    local expected = new_goal ~= nil and deep_copy(new_goal) or nil
    local gen = generation
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        if not values_equal(goals[session], expected) then
            return
        end
        sync_state_ui(session, expected)
    end)
end

--- Visually dismiss the statusline `◎ done` marker after the user submits the
--- next ordinary prompt while the mirrored goal is `achieved`. Purely visual:
--- the mirror, the Goal panel and the loop integration keep the real state,
--- and no nil state change is broadcast to them. Returns false (no-op) for a
--- non-table session, a non-achieved (or absent) goal, or an already-dismissed
--- achieved goal.
---@param session pi.Session
---@return boolean
function M.on_prompt_submitted(session)
    if type(session) ~= "table" then
        return false
    end
    local goal = goals[session]
    if type(goal) ~= "table" or goal.status ~= "achieved" then
        return false
    end
    if achieved_dismissed[session] == goal.id then
        return false
    end
    achieved_dismissed[session] = goal.id
    local chat = session.chat
    if chat and type(chat.set_goal_summary) == "function" then
        pcall(chat.set_goal_summary, chat, nil)
    end
    return true
end

--- Render one goal-turn system note in the session chat
--- (`◎ Goal · turn <n>/<max>` or `◎ Goal · turn <n>` without a budget).
---@param session pi.Session
---@param message table
function M.on_turn_message(session, message)
    if type(session) ~= "table" or type(message) ~= "table" then
        return
    end
    local details = message.details
    if type(details) ~= "table" then
        return
    end
    local goal_id = details.goal_id
    if type(goal_id) ~= "string" or goal_id == "" then
        return
    end
    local turn = tonumber(details.turn)
    if not turn or turn < 0 or turn ~= math.floor(turn) or turn == math.huge then
        return
    end
    turn = math.floor(turn)
    local chat = session.chat
    if not chat or type(chat.append_system_note) ~= "function" then
        return
    end
    local seen = seen_turns[session]
    if not seen then
        seen = {}
        seen_turns[session] = seen
    end
    local key = sanitize_line(goal_id) .. ":" .. tostring(turn)
    if seen[key] then
        return
    end
    seen[key] = true
    local budget = parse_budget(details.max_turns)
    if not budget then
        local mirror = goals[session]
        if type(mirror) == "table" then
            budget = parse_budget(mirror.max_turns)
        end
    end
    local budget_suffix = (budget and budget > 0) and ("/" .. sanitize_line(tostring(budget))) or ""
    local label = goal_glyph() .. " Goal · turn " .. sanitize_line(tostring(turn)) .. budget_suffix
    pcall(chat.append_system_note, chat, { { label, "PiGoalMessageLabel" } }, { gap_above = true, tight_below = true })
end

--- Reset the per-session rendered-turn dedupe after the chat history was wiped
--- and will be replayed from scratch: every goal turn must render again. A
--- compaction rebuild legitimately only re-renders the post-compaction tail.
---@param session pi.Session
function M.on_history_cleared(session)
    if type(session) ~= "table" then
        return
    end
    seen_turns[session] = nil
end

--- Mark the start of a conversation replacement for `session`. Bumps the
--- session's monotonic watermark; must be called before the replacement RPC
--- request is sent so any digest for the new conversation is stamped at (or
--- after) this epoch.
---@param session pi.Session
function M.on_conversation_started(session)
    if type(session) ~= "table" then
        return
    end
    replace_epochs[session] = (replace_epochs[session] or 0) + 1
end

--- Clear the mirrored goal after the conversation was replaced (branch switch /
--- reload) and refresh the UI as empty. A mirror written by a digest at the
--- current replacement epoch belongs to the new conversation and is kept.
---@param session pi.Session
function M.on_conversation_replaced(session)
    if type(session) ~= "table" then
        return
    end
    local epoch = replace_epochs[session]
    if epoch ~= nil then
        local stamp = mirror_stamps[session]
        if stamp ~= nil and stamp >= epoch then
            return
        end
    end
    goals[session] = nil
    seen_turns[session] = nil
    achieved_dismissed[session] = nil
    mirror_stamps[session] = nil
    local gen = generation
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        if goals[session] ~= nil then
            return
        end
        local chat = session.chat
        if chat and type(chat.set_goal_summary) == "function" then
            pcall(chat.set_goal_summary, chat, nil)
        end
        local ok, UI = pcall(require, "pi.ui.goal")
        if ok and type(UI) == "table" and type(UI.on_state_change) == "function" then
            pcall(UI.on_state_change, session, nil)
        end
        if package.loaded["pi.loop"] then
            local ok_loop, Loop = pcall(require, "pi.loop")
            if ok_loop and type(Loop) == "table" and type(Loop.on_goal_state_change) == "function" then
                pcall(Loop.on_goal_state_change, session)
            end
        end
    end)
end

--- Clear the mirrored goal after a session closed, clear its statusline
--- summary and close its panel if open.
---@param session pi.Session
function M.on_session_closed(session)
    if type(session) ~= "table" then
        return
    end
    goals[session] = nil
    seen_turns[session] = nil
    replace_epochs[session] = nil
    achieved_dismissed[session] = nil
    mirror_stamps[session] = nil
    local gen = generation
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        local chat = session.chat
        if chat and type(chat.set_goal_summary) == "function" then
            pcall(chat.set_goal_summary, chat, nil)
        end
        local ok, UI = pcall(require, "pi.ui.goal")
        if ok and type(UI) == "table" then
            if type(UI.close_for_session) == "function" then
                pcall(UI.close_for_session, session)
            end
            if type(UI.on_state_change) == "function" then
                pcall(UI.on_state_change, session, nil)
            end
        end
        if package.loaded["pi.loop"] then
            local ok_loop, Loop = pcall(require, "pi.loop")
            if ok_loop and type(Loop) == "table" and type(Loop.on_goal_state_change) == "function" then
                pcall(Loop.on_goal_state_change, session)
            end
        end
    end)
end

--- Lazily load the goal UI module.
---@return table?
local function ui_module()
    local ok, UI = pcall(require, "pi.ui.goal")
    if ok and type(UI) == "table" then
        return UI
    end
    return nil
end

--- Handle `/goal ...` slash commands from the chat prompt. Presentation
--- commands open the panel/form locally; every other subcommand or start
--- invocation is forwarded straight to the backend extension command over
--- RPC without rendering an optimistic user message (extension commands are
--- consumed by pi and never start a run, so the normal prompt path would
--- leave a phantom conversation line). Always returns true for a `/goal`
--- prefixed input.
---@param session pi.Session
---@param text string
---@return boolean
function M.handle_slash(session, text)
    if type(text) ~= "string" then
        return false
    end
    local trimmed = vim.trim(text)
    if trimmed ~= "/goal" and not trimmed:match("^/goal%s") then
        return false
    end
    if trimmed == "/goal" or trimmed == "/goal history" then
        M.open_panel()
        return true
    end
    if trimmed == "/goal edit" then
        local UI = ui_module()
        if UI and type(UI.open_form) == "function" then
            pcall(UI.open_form, session)
        else
            warn("Goal editor is unavailable")
        end
        return true
    end
    M.send_command(session, trimmed)
    return true
end

--- Send a prompt command to the session's backend RPC process.
---@param session pi.Session?
---@param text string
---@return boolean
function M.send_command(session, text)
    if type(session) ~= "table" then
        warn("No active session")
        return false
    end
    if type(text) ~= "string" or text == "" then
        warn("Goal command is empty")
        return false
    end
    local rpc = session.rpc
    if type(rpc) ~= "table" or type(rpc.send) ~= "function" then
        warn("No active RPC process")
        return false
    end
    local ok, sent = pcall(rpc.send, rpc, { type = "prompt", message = text })
    if not ok or not sent then
        warn("Failed to send goal command")
        return false
    end
    return true
end

--- Handle `:PiGoal <args>` (empty args toggle the panel in the command layer).
---@param session pi.Session?
---@param args string
---@return boolean
function M.run_command(session, args)
    if type(args) ~= "string" then
        args = args == nil and "" or tostring(args)
    end
    local trimmed = vim.trim(args)
    if trimmed == "edit" then
        local UI = ui_module()
        if UI and type(UI.open_form) == "function" then
            pcall(UI.open_form, session)
        else
            warn("Goal editor is unavailable")
        end
        return true
    end
    if trimmed == "history" or trimmed == "status" then
        M.open_panel()
        return true
    end
    if trimmed == "pause" or trimmed == "resume" or trimmed == "clear" then
        return M.send_command(session, "/goal " .. trimmed)
    end
    warn("Usage: :PiGoal [edit|history|status|pause|resume|clear]")
    return false
end

--- Quote one argument for the backend `/goal` parser (double quotes with
--- backslash and quote escapes).
---@param value string
---@return string
local function quote_arg(value)
    local escaped = tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"')
    return '"' .. escaped .. '"'
end

--- Parse a duration (`90s` / `10m` / `2h` / `1d`, or a bare `0`) into
--- milliseconds, mirroring the backend's `--time` grammar.
---@param value any
---@return integer?
local function parse_duration(value)
    local text = vim.trim(tostring(value or ""))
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

--- Start a goal in the current session (or `session` when supplied).
---@param opts string|{ objective?: string, done_when?: string, turns?: integer|string, tokens?: integer|string, cost?: number|string, wall?: integer|string, verify?: string }
---@param session? pi.Session
---@return boolean
function M.start(opts, session)
    local objective, done_when, turns, tokens, cost, wall, verify
    if type(opts) == "string" then
        objective = opts
    elseif type(opts) == "table" then
        objective = opts.objective
        done_when = opts.done_when
        turns = opts.turns
        tokens = opts.tokens
        cost = opts.cost
        wall = opts.wall
        verify = opts.verify
    else
        warn("Goal objective is required")
        return false
    end
    if type(objective) ~= "string" or vim.trim(objective) == "" then
        warn("Goal objective is required")
        return false
    end
    local target = session
    if target == nil then
        target = current_session()
    end
    if target == nil then
        warn("No active session")
        return false
    end
    local parts = { "/goal", quote_arg(objective) }
    if type(done_when) == "string" and vim.trim(done_when) ~= "" then
        parts[#parts + 1] = "--done"
        parts[#parts + 1] = quote_arg(done_when)
    end
    if type(verify) == "string" and vim.trim(verify) ~= "" then
        parts[#parts + 1] = "--verify"
        parts[#parts + 1] = quote_arg(verify)
    end
    if turns ~= nil and turns ~= "" then
        local turns_text
        if type(turns) == "number" then
            if turns == turns and turns >= 0 and turns < math.huge and turns == math.floor(turns) then
                turns_text = tostring(math.floor(turns))
            end
        elseif type(turns) == "string" then
            local trimmed = vim.trim(turns)
            if trimmed:match("^%d+$") then
                turns_text = trimmed
            end
        end
        if not turns_text then
            warn("turns must be a non-negative integer")
            return false
        end
        parts[#parts + 1] = "--turns"
        parts[#parts + 1] = turns_text
    end
    if tokens ~= nil and tokens ~= "" then
        local tokens_text
        if type(tokens) == "number" then
            if tokens == tokens and tokens >= 0 and tokens < math.huge and tokens == math.floor(tokens) then
                tokens_text = tostring(math.floor(tokens))
            end
        elseif type(tokens) == "string" then
            local trimmed = vim.trim(tokens)
            if trimmed:match("^%d+$") then
                tokens_text = trimmed
            end
        end
        if not tokens_text then
            warn("tokens must be a non-negative integer")
            return false
        end
        parts[#parts + 1] = "--tokens"
        parts[#parts + 1] = tokens_text
    end
    if cost ~= nil and cost ~= "" then
        local cost_text
        if type(cost) == "number" then
            if cost == cost and cost >= 0 and cost < math.huge then
                cost_text = tostring(cost)
            end
        elseif type(cost) == "string" then
            local trimmed = vim.trim(cost)
            if trimmed:match("^%d+%.?%d*$") or trimmed:match("^%.%d+$") then
                cost_text = trimmed
            end
        end
        if not cost_text then
            warn("cost must be a non-negative number")
            return false
        end
        parts[#parts + 1] = "--cost"
        parts[#parts + 1] = cost_text
    end
    if wall ~= nil and wall ~= "" then
        local wall_text
        if type(wall) == "number" then
            if wall == wall and wall >= 0 and wall < math.huge then
                if wall > 0 then
                    -- `wall` is milliseconds; `--time` wants an explicit unit.
                    wall_text = tostring(math.max(1, math.ceil(wall / 1000))) .. "s"
                else
                    wall_text = "0"
                end
            end
        elseif type(wall) == "string" then
            local parsed = parse_duration(wall)
            if parsed ~= nil then
                wall_text = vim.trim(wall)
            end
        end
        if not wall_text then
            warn("wall must be a duration (90s, 10m, 2h, 1d) or milliseconds")
            return false
        end
        parts[#parts + 1] = "--time"
        parts[#parts + 1] = wall_text
    end
    return M.send_command(target, table.concat(parts, " "))
end

---@param command string
---@return boolean
local function control(command)
    local session = current_session()
    if not session then
        warn("No active session")
        return false
    end
    return M.send_command(session, "/goal " .. command)
end

--- Pause the current session's goal.
---@return boolean
function M.pause()
    return control("pause")
end

--- Resume the current session's goal.
---@return boolean
function M.resume()
    return control("resume")
end

--- Clear the current session's goal.
---@return boolean
function M.clear()
    return control("clear")
end

--- Open the goal edit form for the current session's goal.
---@return boolean
function M.edit()
    local session = current_session()
    if not session then
        warn("No active session")
        return false
    end
    local UI = ui_module()
    if not UI or type(UI.open_form) ~= "function" then
        warn("Goal editor is unavailable")
        return false
    end
    local ok, result = pcall(UI.open_form, session)
    if not ok then
        warn("Failed to open goal editor: " .. tostring(result))
        return false
    end
    return result ~= false
end

--- Toggle the goal panel in the current tab.
function M.toggle_panel()
    local UI = ui_module()
    if UI and type(UI.toggle) == "function" then
        pcall(UI.toggle)
    end
end

--- Open (or focus) the goal panel in the current tab.
function M.open_panel()
    local UI = ui_module()
    if UI and type(UI.open) == "function" then
        pcall(UI.open)
    end
end

--- Close the goal panel in the current tab.
function M.close_panel()
    local UI = ui_module()
    if UI and type(UI.close) == "function" then
        pcall(UI.close)
    end
end

--- Clear all mirrored state (tests).
function M._reset()
    generation = generation + 1
    goals = setmetatable({}, { __mode = "k" })
    seen_turns = setmetatable({}, { __mode = "k" })
    replace_epochs = setmetatable({}, { __mode = "k" })
    mirror_stamps = setmetatable({}, { __mode = "k" })
    achieved_dismissed = setmetatable({}, { __mode = "k" })
    state_path_override = nil
    publish_warned = false
end

return M
