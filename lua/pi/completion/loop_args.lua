--- Argument completion for the `/loop` slash-command prompt syntax.
---
--- Pure Lua module: `pi.config`, `pi.loop` and `pi.sessions.manager` are
--- required lazily inside the functions that need them (startup budget / G20).

local M = {}

local MINUTE_MS = 60000
local HOUR_MS = 3600000
local DAY_MS = 86400000

local FALLBACK_MIN_INTERVAL_MS = 60000
local FALLBACK_DEFAULT_INTERVAL_MS = 600000
local FALLBACK_MAX_TTL_MS = 30 * DAY_MS

---@type table<string, boolean>
local OPTION_KEYS = {
    max = true,
    ["for"] = true,
    ["until"] = true,
    cron = true,
    at = true,
    tz = true,
    pace = true,
    context = true,
}

---@type string[]
local OPTION_ORDER = { "cron", "at", "tz", "max", "for", "until", "pace", "context" }

---@type table<string, boolean>
local QUOTED_KEYS = {
    cron = true,
    at = true,
    tz = true,
    pace = true,
    context = true,
}

---@type table<string, string>
local OPTION_DESCRIPTIONS = {
    cron = 'Cron schedule (5 fields; quote if spaces), e.g. "0 9 * * 1-5"',
    at = "Daily time HH:MM (24-hour), e.g. 09:30",
    tz = "IANA time zone for cron=/at=, e.g. Asia/Shanghai",
    max = "Stop after N rounds (positive integer; default unlimited)",
    ["for"] = "Expire after duration (max 30d), e.g. 2h",
    ["until"] = "Stop when the last reply contains TEXT (single token)",
    pace = "Pacing mode: fixed (default) or auto (model-chosen; not with cron=/at=)",
    context = "Per-round context: reuse (session conversation) or fresh (clean loop_round child session)",
}

---@type string[]
local MANAGEMENT_ORDER = { "list", "status", "pause", "resume", "run", "stop" }

--- `:PiLoop` subcommand candidates (the `/loop` slash grammar deliberately
--- keeps `MANAGEMENT_ORDER` above and does not offer `console`).
---@type string[]
M.PI_COMMAND_ORDER = { "start", "form", "list", "status", "pause", "resume", "run", "stop", "console" }

---@type table<string, string>
M.PI_COMMAND_DESCRIPTIONS = {
    console = "Open the Loop task center",
}

---@type table<string, boolean>
local MANAGEMENT_SET = {
    list = true,
    status = true,
    pause = true,
    resume = true,
    run = true,
    stop = true,
}

---@type table<string, string>
local MANAGEMENT_DESCRIPTIONS = {
    list = "List active loops",
    status = "Show loop status (optional id)",
    pause = "Pause a loop (optional id)",
    resume = "Resume a paused loop (optional id)",
    run = "Run a loop once now (optional id)",
    stop = "Stop and remove a loop (optional id)",
}

---@type { value: string, ms: integer }[]
local INTERVAL_PRESETS = {
    { value = "1m", ms = 60000 },
    { value = "5m", ms = 300000 },
    { value = "10m", ms = 600000 },
    { value = "15m", ms = 900000 },
    { value = "30m", ms = 1800000 },
    { value = "1h", ms = 3600000 },
    { value = "2h", ms = 7200000 },
    { value = "6h", ms = 21600000 },
    { value = "12h", ms = 43200000 },
    { value = "1d", ms = 86400000 },
}

---@type string[]
local FOR_PRESETS = { "30m", "1h", "2h", "6h", "12h", "1d", "7d", "30d" }

---@type string[]
local MAX_PRESETS = { "1", "3", "5", "10", "20", "50" }

---@type { value: string, description: string }[]
local CRON_PRESETS = {
    { value = "*/5 * * * *", description = "Every 5 minutes" },
    { value = "0 * * * *", description = "Hourly" },
    { value = "0 9 * * 1-5", description = "Weekdays at 09:00" },
    { value = "0 0 * * *", description = "Daily at midnight" },
    { value = "0 9 * * *", description = "Daily at 09:00" },
}

---@type string[]
local AT_PRESETS = { "00:00", "09:00", "09:30", "12:00", "18:00", "21:00" }

---@type string[]
local TZ_PRESETS = {
    "UTC",
    "local",
    "Asia/Shanghai",
    "Asia/Tokyo",
    "Asia/Singapore",
    "Asia/Kolkata",
    "Asia/Dubai",
    "Europe/London",
    "Europe/Berlin",
    "Europe/Paris",
    "Europe/Moscow",
    "America/New_York",
    "America/Chicago",
    "America/Denver",
    "America/Los_Angeles",
    "America/Sao_Paulo",
    "Australia/Sydney",
    "Pacific/Auckland",
}

---@class pi.LoopArgCandidate
---@field label string Display label
---@field insert string Insert text
---@field kind "option"|"value"|"duration"|"subcommand"|"loop"
---@field description string Menu description

---@class pi.LoopArgToken
---@field text string
---@field start_col integer 0-based byte offset of the token start

---@class pi.LoopArgCompletion
---@field items pi.LoopArgCandidate[]
---@field start_col integer 0-based byte offset, replacement start
---@field end_col integer 0-based exclusive end (equal to #before)

---@class pi.LoopArgValueSpec
---@field value string
---@field description string
---@field kind "value"|"duration"
---@field ms? integer

---@return table?
local function loop_module()
    local ok, Loop = pcall(require, "pi.loop")
    if ok and type(Loop) == "table" then
        return Loop
    end
    return nil
end

---@return table?
local function loop_config()
    local ok, Config = pcall(require, "pi.config")
    if ok and type(Config) == "table" and type(Config.options) == "table" then
        local cfg = Config.options.loop
        if type(cfg) == "table" then
            return cfg
        end
    end
    return nil
end

---@param ms integer
---@return string
local function format_duration(ms)
    if ms % DAY_MS == 0 then
        return string.format("%dd", ms / DAY_MS)
    end
    if ms % HOUR_MS == 0 then
        return string.format("%dh", ms / HOUR_MS)
    end
    if ms % MINUTE_MS == 0 then
        return string.format("%dm", ms / MINUTE_MS)
    end
    local seconds = string.format("%.3f", ms / 1000)
    seconds = seconds:gsub("0+$", ""):gsub("%.$", "")
    return seconds .. "s"
end

---@param value string
---@param prefix string
---@return boolean
local function starts_with_ci(value, prefix)
    if prefix == "" then
        return true
    end
    return value:sub(1, #prefix):lower() == prefix:lower()
end

---@param value string
---@return string
local function strip_quotes(value)
    local first = value:sub(1, 1)
    if (first == '"' or first == "'") and #value >= 2 and value:sub(-1) == first then
        return value:sub(2, -2)
    end
    return value
end

---@param token string
---@param Loop table?
---@return boolean
local function looks_duration(token, Loop)
    if Loop and type(Loop.looks_duration_token) == "function" then
        local ok, result = pcall(Loop.looks_duration_token, token)
        return ok and result == true
    end
    return token:match("^[%-+]?%d+%.?%d*[%a]$") ~= nil or token:match("^[%-+]?%.%d+[%a]$") ~= nil
end

---@param token string
---@param Loop table?
---@return integer? ms
local function parse_duration(token, Loop)
    if not Loop or type(Loop.parse_duration_token) ~= "function" then
        return nil
    end
    local ok, ms = pcall(Loop.parse_duration_token, token)
    if ok and type(ms) == "number" and ms > 0 then
        return ms
    end
    return nil
end

---@param command string
---@param Loop table?
---@return boolean
local function is_management_command(command, Loop)
    local map = Loop and Loop.MANAGEMENT_COMMANDS
    if type(map) == "table" then
        local value = map[command]
        return value ~= nil and value ~= false
    end
    return MANAGEMENT_SET[command] == true
end

---@param before string
---@return pi.LoopArgToken[] completed
---@return pi.LoopArgToken current
local function tokenize_args(before)
    local n = #before
    ---@type pi.LoopArgToken[]
    local tokens = {}
    ---@type pi.LoopArgToken?
    local current = nil
    local i = 6 -- byte after "/loop"; trigger guarantees byte 6 is whitespace
    while i <= n do
        local ch = before:sub(i, i)
        if ch:match("%s") then
            i = i + 1
        else
            local token_start = i
            local chars = {}
            local quote = nil
            local token_key = nil
            local expect_quote = false
            while i <= n do
                ch = before:sub(i, i)
                if quote then
                    chars[#chars + 1] = ch
                    if ch == quote then
                        quote = nil
                    end
                    i = i + 1
                elseif ch:match("%s") then
                    break
                else
                    if expect_quote then
                        expect_quote = false
                        if ch == '"' or ch == "'" then
                            quote = ch
                        end
                    end
                    if ch == "=" and token_key == nil then
                        token_key = table.concat(chars)
                        expect_quote = QUOTED_KEYS[token_key] == true
                    end
                    chars[#chars + 1] = ch
                    i = i + 1
                end
            end
            local token = { text = table.concat(chars), start_col = token_start - 1 }
            if i > n then
                current = token
            else
                tokens[#tokens + 1] = token
            end
        end
    end
    if not current then
        current = { text = "", start_col = n }
    end
    return tokens, current
end

---@param token pi.LoopArgToken
---@param Loop table?
---@return "option"|"duration"|"prompt"
---@return string? key
---@return string? value
local function classify_token(token, Loop)
    local key, value = token.text:match("^([%a_]+)=(.*)$")
    if key and OPTION_KEYS[key] then
        return "option", key, value
    end
    if looks_duration(token.text, Loop) then
        return "duration", nil, nil
    end
    return "prompt", nil, nil
end

---@param loop table
---@return string
local function loop_schedule_text(loop)
    if type(loop.cron) == "string" and loop.cron ~= "" then
        local text = "cron=" .. loop.cron
        if type(loop.tz) == "string" and loop.tz ~= "" then
            text = text .. " tz=" .. loop.tz
        end
        return text
    end
    if
        type(loop.interval_ms) == "number"
        and loop.interval_ms == loop.interval_ms
        and loop.interval_ms > 0
        and loop.interval_ms < math.huge
    then
        return "every " .. format_duration(math.floor(loop.interval_ms))
    end
    return "unscheduled"
end

---@param prompt any
---@return string
local function prompt_summary(prompt)
    if type(prompt) ~= "string" then
        return ""
    end
    local text = prompt:gsub("[%c]", " ")
    text = text:gsub("%s+", " ")
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    if #text > 60 then
        local limit = 57
        while limit > 0 do
            local next_byte = text:byte(limit + 1)
            if not next_byte or next_byte < 0x80 or next_byte > 0xbf then
                break
            end
            limit = limit - 1
        end
        text = text:sub(1, limit) .. "..."
    end
    return text
end

---@param prefix string
---@return pi.LoopArgCandidate[]
local function loop_id_candidates(prefix)
    local ok_manager, Manager = pcall(require, "pi.sessions.manager")
    if not ok_manager or type(Manager) ~= "table" or type(Manager.get) ~= "function" then
        return {}
    end
    local ok_get, session = pcall(Manager.get)
    if not ok_get or session == nil then
        return {}
    end
    local ok_loop, Loop = pcall(require, "pi.loop")
    if not ok_loop or type(Loop) ~= "table" or type(Loop.list) ~= "function" then
        return {}
    end
    local ok_list, loops = pcall(Loop.list, session)
    if not ok_list or type(loops) ~= "table" then
        return {}
    end
    local items = {}
    for _, loop in ipairs(loops) do
        if type(loop) == "table" and type(loop.id) == "string" and loop.id ~= "" then
            local id = loop.id:lower()
            if starts_with_ci(id, prefix) then
                local state = type(loop.state) == "string" and loop.state or "unknown"
                local description = state .. " · " .. loop_schedule_text(loop) .. " · " .. prompt_summary(loop.prompt)
                items[#items + 1] = {
                    label = id,
                    insert = id,
                    kind = "loop",
                    description = description,
                }
            end
        end
    end
    return items
end

---@param value string
---@param description string
---@param kind "value"|"duration"
---@param ms integer?
---@return pi.LoopArgValueSpec
local function value_spec(value, description, kind, ms)
    return { value = value, description = description, kind = kind, ms = ms }
end

---@param specs pi.LoopArgValueSpec[]
---@param prefix string
---@param key string
---@param quote string?
---@return pi.LoopArgCandidate[]
local function value_specs_to_candidates(specs, prefix, key, quote)
    local items = {}
    for _, spec in ipairs(specs) do
        if starts_with_ci(spec.value, prefix) then
            local label = spec.value
            local insert = spec.value
            if key == "cron" and quote == nil then
                label = '"' .. spec.value .. '"'
                insert = label
            elseif quote ~= nil then
                insert = spec.value .. quote
            end
            items[#items + 1] = {
                label = label,
                insert = insert,
                kind = spec.kind,
                description = spec.description,
            }
        end
    end
    return items
end

---@return string?
local function default_tz_value()
    local cfg = loop_config()
    if not cfg or type(cfg.cron) ~= "table" then
        return nil
    end
    local value = cfg.cron.default_tz
    if type(value) == "string" and value ~= "" and value ~= "local" then
        return value
    end
    return nil
end

---@return "fresh"|"reuse"
local function default_context_value()
    local cfg = loop_config()
    if cfg and cfg.context == "fresh" then
        return "fresh"
    end
    return "reuse"
end

---@param Loop table?
---@return integer
local function effective_default_interval_ms(Loop)
    local min_ms = FALLBACK_MIN_INTERVAL_MS
    local fallback_ms = FALLBACK_DEFAULT_INTERVAL_MS
    if Loop and type(Loop.MIN_INTERVAL_MS) == "number" then
        min_ms = Loop.MIN_INTERVAL_MS
    end
    if Loop and type(Loop.DEFAULT_INTERVAL_MS) == "number" then
        fallback_ms = Loop.DEFAULT_INTERVAL_MS
    end
    local cfg = loop_config()
    local value = cfg and cfg.default_interval_ms or nil
    if type(value) ~= "number" or value ~= value or value <= 0 or value == math.huge then
        return fallback_ms
    end
    local ms = math.floor(value)
    if ms < min_ms then
        ms = min_ms
    end
    return ms
end

---@param key string
---@param prefix string
---@param quote string?
---@param has_cron_or_at boolean
---@param has_tz boolean
---@param Loop table?
---@return pi.LoopArgCandidate[]
local function complete_option_value(key, prefix, quote, has_cron_or_at, has_tz, Loop)
    if key == "until" then
        return {}
    end
    if key == "cron" then
        local specs = {}
        for _, preset in ipairs(CRON_PRESETS) do
            specs[#specs + 1] = value_spec(preset.value, preset.description, "value")
        end
        return value_specs_to_candidates(specs, prefix, key, quote)
    end
    if key == "at" then
        local specs = {}
        for _, value in ipairs(AT_PRESETS) do
            specs[#specs + 1] = value_spec(value, "Daily at " .. value, "value")
        end
        return value_specs_to_candidates(specs, prefix, key, quote)
    end
    if key == "tz" then
        local specs = {}
        local default_tz = default_tz_value()
        local present = {}
        for _, value in ipairs(TZ_PRESETS) do
            present[value] = true
            local description
            if value == "UTC" then
                description = "UTC"
            elseif value == "local" then
                description = "System local time zone"
            else
                description = "IANA time zone"
            end
            if default_tz == value then
                description = description .. " (default)"
            end
            specs[#specs + 1] = value_spec(value, description, "value")
        end
        if default_tz and not present[default_tz] then
            specs[#specs + 1] = value_spec(default_tz, "IANA time zone (default)", "value")
        end
        return value_specs_to_candidates(specs, prefix, key, quote)
    end
    if key == "max" then
        local specs = {}
        for _, value in ipairs(MAX_PRESETS) do
            specs[#specs + 1] = value_spec(value, "Run at most " .. value .. " rounds", "value")
        end
        return value_specs_to_candidates(specs, prefix, key, quote)
    end
    if key == "for" then
        local specs = {}
        local seen = {}
        for _, value in ipairs(FOR_PRESETS) do
            seen[value] = true
            specs[#specs + 1] = value_spec(value, "Expire after " .. value, "duration")
        end
        if prefix:match("^%d+%.?%d*$") then
            local max_ttl = FALLBACK_MAX_TTL_MS
            if Loop and type(Loop.MAX_TTL_MS) == "number" then
                max_ttl = Loop.MAX_TTL_MS
            end
            for _, unit in ipairs({ "s", "m", "h", "d" }) do
                local value = prefix .. unit
                if not seen[value] then
                    local ms = parse_duration(value, Loop)
                    if ms and ms <= max_ttl then
                        seen[value] = true
                        specs[#specs + 1] = value_spec(value, "Expire after " .. value, "duration", ms)
                    end
                end
            end
        end
        return value_specs_to_candidates(specs, prefix, key, quote)
    end
    if key == "pace" then
        local specs = {}
        if not has_cron_or_at and not has_tz then
            specs[#specs + 1] = value_spec("auto", "Model-chosen delay (conflicts with cron=/at=)", "value")
        end
        specs[#specs + 1] = value_spec("fixed", "Fixed interval (default)", "value")
        return value_specs_to_candidates(specs, prefix, key, quote)
    end
    if key == "context" then
        local default_context = default_context_value()
        local fresh_desc = "Run each round in a clean loop_round child session"
        local reuse_desc = "Run rounds in this session conversation"
        if default_context == "fresh" then
            fresh_desc = fresh_desc .. " (default)"
        else
            reuse_desc = reuse_desc .. " (default)"
        end
        local specs = {
            value_spec("fresh", fresh_desc, "value"),
            value_spec("reuse", reuse_desc, "value"),
        }
        return value_specs_to_candidates(specs, prefix, key, quote)
    end
    return {}
end

---@param prefix string
---@param used_keys table<string, boolean>
---@param has_duration boolean
---@param has_cron_or_at boolean
---@param pace_auto boolean
---@return pi.LoopArgCandidate[]
local function complete_options(prefix, used_keys, has_duration, has_cron_or_at, pace_auto)
    local items = {}
    for _, key in ipairs(OPTION_ORDER) do
        local skip = used_keys[key] == true
        if not skip then
            if key == "cron" or key == "at" then
                skip = has_duration or has_cron_or_at or pace_auto
            elseif key == "tz" then
                skip = has_duration or pace_auto
            end
        end
        if not skip then
            local insert = key .. "="
            if starts_with_ci(insert, prefix) then
                items[#items + 1] = {
                    label = insert,
                    insert = insert,
                    kind = "option",
                    description = OPTION_DESCRIPTIONS[key],
                }
            end
        end
    end
    return items
end

---@param prefix string
---@param Loop table?
---@return pi.LoopArgCandidate[]
local function complete_interval_durations(prefix, Loop)
    local min_ms = FALLBACK_MIN_INTERVAL_MS
    if Loop and type(Loop.MIN_INTERVAL_MS) == "number" then
        min_ms = Loop.MIN_INTERVAL_MS
    end
    local default_ms = effective_default_interval_ms(Loop)

    ---@type { value: string, ms: integer }[]
    local base = {}
    local seen_ms = {}
    for _, preset in ipairs(INTERVAL_PRESETS) do
        base[#base + 1] = { value = preset.value, ms = preset.ms }
        seen_ms[preset.ms] = true
    end
    if not seen_ms[default_ms] then
        local value = format_duration(default_ms)
        base[#base + 1] = { value = value, ms = default_ms }
        seen_ms[default_ms] = true
        table.sort(base, function(a, b)
            return a.ms < b.ms
        end)
    end

    ---@type pi.LoopArgValueSpec[]
    local specs = {}
    local seen_value = {}
    for _, entry in ipairs(base) do
        local description = "Run every " .. entry.value
        if entry.ms == default_ms then
            description = description .. " (default)"
        end
        specs[#specs + 1] = value_spec(entry.value, description, "duration", entry.ms)
        seen_value[entry.value] = true
    end

    if prefix:match("^%d+%.?%d*$") then
        for _, unit in ipairs({ "s", "m", "h", "d" }) do
            local value = prefix .. unit
            if not seen_value[value] then
                local ms = parse_duration(value, Loop)
                if ms then
                    seen_value[value] = true
                    local description = "Run every " .. value
                    if ms < min_ms then
                        description = description .. " (below 1m clamps to 1m)"
                    end
                    if ms == default_ms then
                        description = description .. " (default)"
                    end
                    specs[#specs + 1] = value_spec(value, description, "duration", ms)
                end
            end
        end
    end

    local items = {}
    for _, spec in ipairs(specs) do
        if starts_with_ci(spec.value, prefix) then
            items[#items + 1] = {
                label = spec.value,
                insert = spec.value,
                kind = spec.kind,
                description = spec.description,
            }
        end
    end
    return items
end

---@param prefix string
---@return pi.LoopArgCandidate[]
local function complete_subcommands(prefix)
    local items = {}
    for _, name in ipairs(MANAGEMENT_ORDER) do
        if starts_with_ci(name, prefix) then
            items[#items + 1] = {
                label = name,
                insert = name,
                kind = "subcommand",
                description = MANAGEMENT_DESCRIPTIONS[name],
            }
        end
    end
    return items
end

---@param before string
---@return pi.LoopArgCompletion?
function M.complete(before)
    if type(before) ~= "string" or not before:match("^/loop%s") then
        return nil
    end
    local Loop = loop_module()
    local completed, current = tokenize_args(before)

    if completed[1] and is_management_command(completed[1].text, Loop) then
        local command = completed[1].text
        if command == "list" then
            return { items = {}, start_col = current.start_col, end_col = #before }
        end
        if #completed >= 2 then
            return { items = {}, start_col = current.start_col, end_col = #before }
        end
        return {
            items = loop_id_candidates(current.text),
            start_col = current.start_col,
            end_col = #before,
        }
    end

    local used_keys = {}
    local has_duration = false
    local has_cron_or_at = false
    local has_tz = false
    local pace_auto = false
    for _, token in ipairs(completed) do
        local kind, key, value = classify_token(token, Loop)
        if kind == "prompt" then
            return nil
        end
        if kind == "option" and key then
            used_keys[key] = true
            if key == "cron" or key == "at" then
                has_cron_or_at = true
            end
            if key == "tz" then
                has_tz = true
            end
            if key == "pace" and strip_quotes(value or "") == "auto" then
                pace_auto = true
            end
        elseif kind == "duration" then
            has_duration = true
        end
    end

    local token_text = current.text
    local eq_key, raw_value = token_text:match("^([^=]*)=(.*)$")
    if eq_key ~= nil then
        if not OPTION_KEYS[eq_key] then
            return nil
        end
        local raw_col = current.start_col + #eq_key + 1
        local first_char = raw_value:sub(1, 1)
        local is_quote = first_char == '"' or first_char == "'"
        if is_quote and not QUOTED_KEYS[eq_key] then
            return { items = {}, start_col = raw_col, end_col = #before }
        end
        local value_prefix = raw_value
        local quote = nil
        local start_col = raw_col
        if is_quote then
            local close_pos = raw_value:find(first_char, 2, true)
            if close_pos then
                return { items = {}, start_col = raw_col + 1, end_col = #before }
            end
            quote = first_char
            value_prefix = raw_value:sub(2)
            start_col = raw_col + 1
        end
        if used_keys[eq_key] then
            return { items = {}, start_col = start_col, end_col = #before }
        end
        if (eq_key == "cron" or eq_key == "at") and (has_cron_or_at or pace_auto or has_duration) then
            return { items = {}, start_col = start_col, end_col = #before }
        end
        if eq_key == "tz" and (has_duration or pace_auto) then
            return { items = {}, start_col = start_col, end_col = #before }
        end
        local items = complete_option_value(eq_key, value_prefix, quote, has_cron_or_at, has_tz, Loop)
        return { items = items, start_col = start_col, end_col = #before }
    end

    if token_text ~= "" and (token_text:sub(1, 1) == '"' or token_text:sub(1, 1) == "'") then
        return nil
    end

    local items = {}
    for _, item in ipairs(complete_options(token_text, used_keys, has_duration, has_cron_or_at, pace_auto)) do
        items[#items + 1] = item
    end
    if not has_duration and not has_cron_or_at and not has_tz then
        for _, item in ipairs(complete_interval_durations(token_text, Loop)) do
            items[#items + 1] = item
        end
    end
    if #completed == 0 then
        for _, item in ipairs(complete_subcommands(token_text)) do
            items[#items + 1] = item
        end
    end
    if #items > 0 then
        return { items = items, start_col = current.start_col, end_col = #before }
    end
    if token_text == "" then
        return { items = {}, start_col = current.start_col, end_col = #before }
    end
    return nil
end

return M
