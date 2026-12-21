--- Pure-Lua self-paced loop marker contract/parser (issue #145, plan A).
---
--- No top-level requires, RPC, IO or Neovim UI dependency: the chat/history/loop
--- modules consume the static instruction suffix, strict marker parser, delay
--- resolution, and streaming/stripping helpers directly.

local M = {}

---@type string
M.INSTRUCTION_MARKER = "<!-- pi-loop-instruction v1 -->"

local INSTRUCTION_LINES = {
    M.INSTRUCTION_MARKER,
    "",
    "Self-paced loop contract: If this turn is part of a self-paced loop, you may",
    "end your final message with exactly one HTML comment of the form",
    '`<!-- pi-loop next=<duration> reason="..." -->` or',
    "`<!-- pi-loop next=stop -->` (`next=done` is equivalent to `next=stop`).",
    "",
    "Rules:",
    "- <duration> is a positive duration with unit s, m, h, or d (for example",
    "  30s, 2m, 1.5m, or 1h).",
    '- reason="..." is optional, must be double-quoted, single-line, must not',
    "  contain -->, and is truncated to 200 bytes.",
    "- The marker must be the last content of your final message (only whitespace",
    "  may follow it).",
    "- Use at most one marker. More than one marker, or any content after the",
    "  marker, makes it invalid.",
    "- Without a valid marker, the loop falls back to its default interval.",
}

---@type string
M.INSTRUCTION = table.concat(INSTRUCTION_LINES, "\n")

---@type string
M.INSTRUCTION_SUFFIX = "\n\n" .. M.INSTRUCTION

local MARKER_PREFIX = "<!-- pi-loop"
local MARKER_OPEN = "<!--"
local MARKER_CLOSE = "-->"
local REASON_MAX_BYTES = 200
local DEFAULT_MIN_MS = 60000
local DEFAULT_MAX_MS = 3600000
local DEFAULT_FALLBACK_MS = 600000

---@type table<string, integer>
local UNIT_MS = {
    s = 1000,
    m = 60000,
    h = 3600000,
    d = 86400000,
}

---@param s string
---@return string
local function trim_whitespace(s)
    local trimmed = s:gsub("^%s+", ""):gsub("%s+$", "")
    return trimmed
end

---@param s string
---@param max_bytes integer
---@return string
local function truncate_utf8(s, max_bytes)
    if #s <= max_bytes then
        return s
    end
    local i = 1
    local n = #s
    while i <= n do
        local b = s:byte(i)
        local len = 1
        if b >= 0xC2 and b <= 0xDF then
            len = 2
        elseif b >= 0xE0 and b <= 0xEF then
            len = 3
        elseif b >= 0xF0 and b <= 0xF4 then
            len = 4
        end
        if i + len - 1 > max_bytes then
            return s:sub(1, i - 1)
        end
        i = i + len
    end
    return s
end

---@param raw string
---@return string|nil
local function sanitize_reason(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil
    end
    local cleaned = raw:gsub("%c", " ")
    cleaned = trim_whitespace(cleaned)
    if cleaned == "" then
        return nil
    end
    cleaned = truncate_utf8(cleaned, REASON_MAX_BYTES)
    if cleaned == "" then
        return nil
    end
    return cleaned
end

---@param text string
---@return integer[]
local function find_marker_occurrences(text)
    local starts = {}
    local pos = 1
    while true do
        local start = text:find(MARKER_PREFIX, pos, true)
        if not start then
            break
        end
        starts[#starts + 1] = start
        pos = start + 1
    end
    return starts
end

---@param s string
---@param pos integer
---@return integer
local function skip_inline_ws(s, pos)
    local n = #s
    while pos <= n do
        local ch = s:sub(pos, pos)
        if ch ~= " " and ch ~= "\t" then
            break
        end
        pos = pos + 1
    end
    return pos
end

---@param body string
---@return table|nil, string|nil
local function parse_marker_body(body)
    if body == "" or (body:sub(1, 1) ~= " " and body:sub(1, 1) ~= "\t") then
        return nil, "invalid"
    end
    if body:find("[\r\n]") then
        return nil, "invalid"
    end
    local n = #body
    local pos = 1
    local has_next = false
    local has_reason = false
    local action = nil
    local delay_ms = nil
    local reason = nil

    while true do
        pos = skip_inline_ws(body, pos)
        if pos > n then
            break
        end
        local eq = body:find("=", pos, true)
        if not eq then
            return nil, "invalid"
        end
        local key = body:sub(pos, eq - 1)
        if key ~= "next" and key ~= "reason" then
            return nil, "invalid"
        end
        if key == "next" then
            if has_next then
                return nil, "invalid"
            end
            has_next = true
            pos = eq + 1
            local value_start = pos
            while pos <= n do
                local ch = body:sub(pos, pos)
                if ch == " " or ch == "\t" then
                    break
                end
                pos = pos + 1
            end
            local value = body:sub(value_start, pos - 1)
            if value == "" then
                return nil, "invalid"
            end
            if value == "stop" or value == "done" then
                action = "stop"
            else
                local ms = M.parse_duration(value)
                if not ms then
                    return nil, "invalid"
                end
                action = "delay"
                delay_ms = ms
            end
        else
            if has_reason then
                return nil, "invalid"
            end
            has_reason = true
            pos = eq + 1
            if pos > n or body:sub(pos, pos) ~= '"' then
                return nil, "invalid"
            end
            pos = pos + 1
            local close_quote = body:find('"', pos, true)
            if not close_quote then
                return nil, "invalid"
            end
            local raw_reason = body:sub(pos, close_quote - 1)
            pos = close_quote + 1
            if pos <= n then
                local ch = body:sub(pos, pos)
                if ch ~= " " and ch ~= "\t" then
                    return nil, "invalid"
                end
            end
            reason = sanitize_reason(raw_reason)
        end
    end

    if not has_next then
        return nil, "invalid"
    end
    if action == "stop" then
        return { action = "stop", reason = reason }, nil
    end
    return { action = "delay", delay_ms = delay_ms, reason = reason }, nil
end

--- Append the fixed self-paced loop instruction suffix to a prompt.
---@param text string
---@return string
function M.append_instruction(text)
    return text .. M.INSTRUCTION_SUFFIX
end

--- Strip the fixed instruction suffix only on an exact suffix match.
---@param text string
---@return string, boolean
function M.strip_instruction(text)
    if type(text) ~= "string" then
        return text, false
    end
    local suffix = M.INSTRUCTION_SUFFIX
    if #text >= #suffix and text:sub(-#suffix) == suffix then
        return text:sub(1, #text - #suffix), true
    end
    if text == M.INSTRUCTION then
        return "", true
    end
    return text, false
end

--- Parse a loop duration token: positive number with unit s/m/h/d, decimals allowed.
---@param text string
---@return integer|nil, string|nil
function M.parse_duration(text)
    if type(text) ~= "string" then
        return nil, "invalid duration"
    end
    local s = trim_whitespace(text)
    if s == "" then
        return nil, "invalid duration"
    end
    if s:sub(1, 1) == "-" or s:sub(1, 1) == "+" then
        return nil, "duration must be positive"
    end
    local unit = s:sub(-1)
    local factor = UNIT_MS[unit]
    if not factor then
        return nil, "invalid duration unit (use s/m/h/d)"
    end
    local number_text = s:sub(1, -2)
    if not (number_text:match("^%d+%.?%d*$") or number_text:match("^%.%d+$")) then
        return nil, "invalid duration '" .. s .. "'"
    end
    local value = tonumber(number_text)
    if not value or value ~= value or value <= 0 or value == math.huge then
        return nil, "duration must be positive"
    end
    local ms = math.floor(value * factor + 0.5)
    if ms ~= ms or ms == math.huge then
        return nil, "duration is too large"
    end
    if ms < 1 then
        return nil, "duration is too small"
    end
    return ms, nil
end

--- Parse the final assistant visible text for a trailing loop marker.
---@param text string
---@return pi.LoopMarkerResult|nil, string|nil
function M.parse(text)
    if type(text) ~= "string" then
        return nil, "invalid"
    end
    local starts = find_marker_occurrences(text)
    if #starts == 0 then
        return nil, "missing"
    end
    if #starts > 1 then
        return nil, "multiple"
    end
    local start = starts[1]
    local close = text:find(MARKER_CLOSE, start + #MARKER_PREFIX, true)
    if not close then
        return nil, "invalid"
    end
    local rest = text:sub(close + #MARKER_CLOSE)
    if rest:find("%S") then
        return nil, "not_at_end"
    end
    local body = text:sub(start + #MARKER_PREFIX, close - 1)
    return parse_marker_body(body)
end

--- Resolve a requested marker delay against loop bounds and a default interval.
---@param requested_ms integer|nil
---@param default_ms integer
---@param min_ms integer
---@param max_ms integer
---@return integer, "marker"|"clamp"|"fallback"
function M.resolve_delay(requested_ms, default_ms, min_ms, max_ms)
    local function normalize(value)
        if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge or value <= 0 then
            return nil
        end
        local ms = math.floor(value)
        if ms < 1 or ms == math.huge then
            return nil
        end
        return ms
    end

    local min_value = normalize(min_ms)
    local max_value = normalize(max_ms)
    if not min_value or not max_value or min_value > max_value then
        min_value = DEFAULT_MIN_MS
        max_value = DEFAULT_MAX_MS
    end

    local fallback = normalize(default_ms)
    if not fallback then
        fallback = DEFAULT_FALLBACK_MS
    end

    local requested = normalize(requested_ms)
    local delay
    local source
    if requested then
        delay = requested
        source = "marker"
    else
        delay = fallback
        source = "fallback"
    end

    if delay < min_value then
        delay = min_value
        if source == "marker" then
            source = "clamp"
        end
    elseif delay > max_value then
        delay = max_value
        if source == "marker" then
            source = "clamp"
        end
    end
    return delay, source
end

--- Strip a valid trailing marker and trailing whitespace from text; invalid text is unchanged.
---@param text string
---@return string, pi.LoopMarkerResult|nil, string|nil
function M.strip_marker(text)
    if type(text) ~= "string" then
        return text, nil, "invalid"
    end
    local result, err = M.parse(text)
    if not result then
        return text, nil, err
    end
    local start = text:find(MARKER_PREFIX, 1, true)
    local prefix = ""
    if start then
        prefix = text:sub(1, start - 1)
    end
    local clean = prefix:gsub("%s+$", "")
    return clean, result, nil
end

--- Incrementally filter streamed assistant text, holding a possible trailing marker.
---@param pending string
---@param delta string
---@return string, string
function M.stream_filter(pending, delta)
    if type(pending) ~= "string" then
        pending = ""
    end
    if type(delta) ~= "string" then
        delta = ""
    end
    local buffer = pending .. delta
    if buffer == "" then
        return "", ""
    end

    local search_pos = 1
    while true do
        local start = buffer:find(MARKER_PREFIX, search_pos, true)
        if not start then
            break
        end
        local close = buffer:find(MARKER_CLOSE, start + #MARKER_PREFIX, true)
        local candidate = false
        if not close then
            candidate = true
        else
            local after = buffer:sub(close + #MARKER_CLOSE)
            if not after:find("%S") then
                candidate = true
            end
        end
        if candidate then
            return buffer:sub(1, start - 1), buffer:sub(start)
        end
        search_pos = start + 1
    end

    local max_k = math.min(#buffer, #MARKER_PREFIX)
    for k = max_k, 1, -1 do
        if buffer:sub(-k) == MARKER_PREFIX:sub(1, k) then
            local cut = #buffer - k
            return buffer:sub(1, cut), buffer:sub(cut + 1)
        end
    end
    return buffer, ""
end

--- Flush the pending stream tail, optionally stripping a valid trailing marker.
---@param pending string
---@param allow_strip boolean
---@return string
function M.stream_finish(pending, allow_strip)
    if type(pending) ~= "string" or pending == "" then
        return ""
    end
    if allow_strip then
        local clean, result = M.strip_marker(pending)
        if result then
            return clean
        end
    end
    return pending
end

return M
