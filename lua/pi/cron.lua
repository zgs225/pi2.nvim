--- Strict 5-field cron parsing, matching, and next-occurrence search.
---
--- Pure LuaJIT module: no top-level requires, no I/O, no polling. A timezone
--- provider is either injected by the caller or loaded lazily through
--- `require("pi.tz").get(nil)`. Provider interface:
---
---   epoch_to_local(epoch_sec) -> { year, month, day, hour, min, sec }
---   local_to_epochs(year, month, day, hour, min, sec) -> sorted integer[]
---
--- Day semantics follow Vixie cron: if either the day-of-month or day-of-week
--- field starts with `*`, the two fields are ANDed; when both are restricted
--- they are ORed. Weekdays are 0-6 with Sunday = 0 and 7 normalized to 0.
--- DST policy is earliest-epoch-only: a nonexistent local time (spring gap)
--- returns no epoch and is skipped; a repeated local time (fall-back) yields
--- more than one epoch but only the earliest is ever used.

local M = {}

---@class pi.CronSpec
---@field expr string Canonical normalized expression
---@field canonical string Canonical normalized expression
---@field minutes integer[] Sorted unique minute values (0-59)
---@field hours integer[] Sorted unique hour values (0-23)
---@field days integer[] Sorted unique day-of-month values (1-31)
---@field months integer[] Sorted unique month values (1-12)
---@field weekdays integer[] Sorted unique weekday values (0-6, Sunday = 0)
---@field minute_set table<integer, boolean>
---@field hour_set table<integer, boolean>
---@field day_set table<integer, boolean>
---@field month_set table<integer, boolean>
---@field weekday_set table<integer, boolean>
---@field dom_star boolean Day-of-month field starts with `*` (Vixie wildcard)
---@field dow_star boolean Day-of-week field starts with `*` (Vixie wildcard)

---@class pi.CronLocalDate
---@field year integer
---@field month integer
---@field day integer
---@field hour integer
---@field min integer
---@field sec integer

---@class pi.CronTzProvider
---@field epoch_to_local fun(epoch_sec: integer): pi.CronLocalDate
---@field local_to_epochs fun(year: integer, month: integer, day: integer, hour: integer, min: integer, sec: integer): integer[]

---@class pi.CronFieldDef
---@field name string
---@field index integer
---@field lo integer
---@field hi integer
---@field norm_lo integer
---@field norm_hi integer
---@field is_weekday boolean

--- Search horizon for `next_after`: ~10 years of civil days.
M.MAX_SEARCH_DAYS = 3662

---@type pi.CronFieldDef[]
local FIELD_DEFS = {
    { name = "minute field", index = 1, lo = 0, hi = 59, norm_lo = 0, norm_hi = 59, is_weekday = false },
    { name = "hour field", index = 2, lo = 0, hi = 23, norm_lo = 0, norm_hi = 23, is_weekday = false },
    { name = "day-of-month field", index = 3, lo = 1, hi = 31, norm_lo = 1, norm_hi = 31, is_weekday = false },
    { name = "month field", index = 4, lo = 1, hi = 12, norm_lo = 1, norm_hi = 12, is_weekday = false },
    { name = "day-of-week field", index = 5, lo = 0, hi = 7, norm_lo = 0, norm_hi = 6, is_weekday = true },
}

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---@param def pi.CronFieldDef
---@param detail string
---@return string
local function field_error(def, detail)
    return string.format("%s (%d): %s", def.name, def.index, detail)
end

---@param text string
---@param def pi.CronFieldDef
---@return integer? value
---@return string? err
local function parse_bound_value(text, def)
    if text == "" then
        return nil, field_error(def, "empty value")
    end
    if not text:match("^%d+$") then
        return nil, field_error(def, string.format("invalid value '%s'", text))
    end
    local value = tonumber(text)
    if not is_finite_number(value) then
        return nil, field_error(def, string.format("invalid value '%s'", text))
    end
    value = math.floor(value)
    if value < def.lo or value > def.hi then
        return nil, field_error(def, string.format("value %s out of range %d-%d", text, def.lo, def.hi))
    end
    return value
end

---@param set table<integer, boolean>
---@param value integer
---@param def pi.CronFieldDef
local function add_value(set, value, def)
    if def.is_weekday and value == 7 then
        value = 0
    end
    set[value] = true
end

---@param item string
---@param def pi.CronFieldDef
---@param set table<integer, boolean>
---@return string? err
local function parse_item(item, def, set)
    if item == "" then
        return field_error(def, "empty list item")
    end

    local slash = item:find("/", 1, true)
    local base = item
    local step = nil
    if slash then
        if item:find("/", slash + 1, true) then
            return field_error(def, string.format("invalid step syntax in '%s'", item))
        end
        base = item:sub(1, slash - 1)
        local step_text = item:sub(slash + 1)
        if base == "" then
            return field_error(def, string.format("missing value before '/' in '%s'", item))
        end
        if step_text == "" then
            return field_error(def, string.format("missing step in '%s'", item))
        end
        if not step_text:match("^%d+$") then
            return field_error(def, string.format("invalid step '%s'", step_text))
        end
        step = tonumber(step_text)
        if not is_finite_number(step) or step < 1 then
            return field_error(def, string.format("invalid step '%s' (must be >= 1)", step_text))
        end
        step = math.floor(step)
    end

    local from, to, single
    if base == "*" then
        from, to = def.lo, def.hi
    else
        local dash = base:find("-", 1, true)
        if dash then
            local left = base:sub(1, dash - 1)
            local right = base:sub(dash + 1)
            if left == "" or right == "" or right:find("-", 1, true) then
                return field_error(def, string.format("invalid range '%s'", base))
            end
            local a, aerr = parse_bound_value(left, def)
            if not a then
                return aerr
            end
            local b, berr = parse_bound_value(right, def)
            if not b then
                return berr
            end
            if a > b then
                return field_error(def, string.format("invalid range '%s' (start > end)", base))
            end
            from, to = a, b
        else
            local a, aerr = parse_bound_value(base, def)
            if not a then
                return aerr
            end
            if step then
                from, to = a, def.hi
            else
                from, to = a, a
                single = true
            end
        end
    end

    if single then
        add_value(set, from, def)
    else
        local increment = step or 1
        for value = from, to, increment do
            add_value(set, value, def)
        end
    end
    return nil
end

---@param raw string
---@param def pi.CronFieldDef
---@return table<integer, boolean>? set
---@return string? err
local function parse_field(raw, def)
    if raw == "" then
        return nil, field_error(def, "empty field")
    end
    local set = {}
    local start = 1
    while true do
        local comma = raw:find(",", start, true)
        local item = comma and raw:sub(start, comma - 1) or raw:sub(start)
        if item == "" then
            return nil, field_error(def, string.format("empty list item in '%s'", raw))
        end
        local err = parse_item(item, def, set)
        if err then
            return nil, err
        end
        if not comma then
            break
        end
        start = comma + 1
    end
    return set
end

---@param set table<integer, boolean>
---@param lo integer
---@param hi integer
---@return integer[]
local function sorted_values(set, lo, hi)
    local values = {}
    for value = lo, hi do
        if set[value] then
            values[#values + 1] = value
        end
    end
    return values
end

---@param set table<integer, boolean>
---@param lo integer
---@param hi integer
---@return boolean
local function is_full(set, lo, hi)
    for value = lo, hi do
        if not set[value] then
            return false
        end
    end
    return true
end

---@param values integer[]
---@return string
local function render_values(values)
    local parts = {}
    for i, value in ipairs(values) do
        parts[i] = tostring(value)
    end
    return table.concat(parts, ",")
end

---@param def pi.CronFieldDef
---@param values integer[]
---@param set table<integer, boolean>
---@return string
local function render_plain_field(def, values, set)
    if is_full(set, def.lo, def.hi) then
        return "*"
    end
    return render_values(values)
end

---@param def pi.CronFieldDef
---@param values integer[]
---@param set table<integer, boolean>
---@param star boolean
---@return string
local function render_day_field(def, values, set, star)
    local full = is_full(set, def.norm_lo, def.norm_hi)
    if star then
        if full then
            return "*"
        end
        if #values == 1 then
            -- A step past the domain keeps only the first value while preserving
            -- the leading `*` wildcard flag.
            return "*/" .. tostring(def.hi + 1)
        end
        local first = values[1]
        local step = values[2] - first
        local progression = first == def.norm_lo and step >= 1
        if progression then
            for i = 1, #values do
                if values[i] ~= first + (i - 1) * step then
                    progression = false
                    break
                end
            end
        end
        if progression then
            return "*/" .. tostring(step)
        end
        -- Keep the leading `*` wildcard flag with a step that yields only the
        -- lowest value, then list the remaining sorted unique values.
        local parts = { "*/" .. tostring(def.hi + 1) }
        for _, value in ipairs(values) do
            if value ~= def.norm_lo then
                parts[#parts + 1] = tostring(value)
            end
        end
        return table.concat(parts, ",")
    end
    -- A non-star full field stays explicit so re-parsing keeps the Vixie
    -- wildcard flag false (DOM/DOW semantics depend on it).
    return render_values(values)
end

---@param value any
---@return pi.CronSpec? spec
---@return string? err
function M.parse(value)
    if type(value) ~= "string" then
        return nil, "cron expression must be a string"
    end
    local trimmed = value:match("^%s*(.-)%s*$")
    if trimmed == "" then
        return nil, "cron expression must not be empty"
    end
    local fields = {}
    for token in trimmed:gmatch("%S+") do
        fields[#fields + 1] = token
    end
    if #fields ~= 5 then
        return nil, string.format("cron expression must have exactly 5 fields, got %d", #fields)
    end

    local sets = {}
    for i, def in ipairs(FIELD_DEFS) do
        local set, err = parse_field(fields[i], def)
        if not set then
            return nil, err
        end
        sets[i] = set
    end

    local minute_set = sets[1]
    local hour_set = sets[2]
    local day_set = sets[3]
    local month_set = sets[4]
    local weekday_set = sets[5]

    local minutes = sorted_values(minute_set, 0, 59)
    local hours = sorted_values(hour_set, 0, 23)
    local days = sorted_values(day_set, 1, 31)
    local months = sorted_values(month_set, 1, 12)
    local weekdays = sorted_values(weekday_set, 0, 6)

    local dom_star = fields[3]:sub(1, 1) == "*"
    local dow_star = fields[5]:sub(1, 1) == "*"

    local canonical_fields = {
        render_plain_field(FIELD_DEFS[1], minutes, minute_set),
        render_plain_field(FIELD_DEFS[2], hours, hour_set),
        render_day_field(FIELD_DEFS[3], days, day_set, dom_star),
        render_plain_field(FIELD_DEFS[4], months, month_set),
        render_day_field(FIELD_DEFS[5], weekdays, weekday_set, dow_star),
    }
    local canonical = table.concat(canonical_fields, " ")

    return {
        expr = canonical,
        canonical = canonical,
        minutes = minutes,
        hours = hours,
        days = days,
        months = months,
        weekdays = weekdays,
        minute_set = minute_set,
        hour_set = hour_set,
        day_set = day_set,
        month_set = month_set,
        weekday_set = weekday_set,
        dom_star = dom_star,
        dow_star = dow_star,
    }
end

---@param value string
---@return string? canonical
---@return string? err
function M.normalize(value)
    local spec, err = M.parse(value)
    if not spec then
        return nil, err
    end
    return spec.canonical
end

---@param value any
---@return string? expr
---@return string? err
function M.parse_at(value)
    if type(value) ~= "string" then
        return nil, "at time must be a string in HH:MM format"
    end
    if #value ~= 5 or not value:match("^%d%d:%d%d$") then
        return nil, string.format("invalid at time '%s' (expected strict HH:MM 24-hour)", value)
    end
    local hour = tonumber(value:sub(1, 2))
    local minute = tonumber(value:sub(4, 5))
    if not hour or hour < 0 or hour > 23 then
        return nil, string.format("invalid at time '%s': hour must be 00-23", value)
    end
    if not minute or minute < 0 or minute > 59 then
        return nil, string.format("invalid at time '%s': minute must be 00-59", value)
    end
    return string.format("%d %d * * *", minute, hour)
end

--- Howard Hinnant's days_from_civil: days since 1970-01-01.
---@param year integer
---@param month integer
---@param day integer
---@return integer
local function days_from_civil(year, month, day)
    local y = year
    if month <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (month + 9) % 12
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

--- Howard Hinnant's civil_from_days: inverse of days_from_civil.
---@param days integer
---@return integer year
---@return integer month
---@return integer day
local function civil_from_days(days)
    local z = days + 719468
    local era = math.floor(z / 146097)
    local doe = z - era * 146097
    local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
    local mp = math.floor((5 * doy + 2) / 153)
    local d = doy - math.floor((153 * mp + 2) / 5) + 1
    local m = mp < 10 and mp + 3 or mp - 9
    if m <= 2 then
        y = y + 1
    end
    return y, m, d
end

--- Sunday = 0 ... Saturday = 6.
---@param year integer
---@param month integer
---@param day integer
---@return integer
local function weekday_from_civil(year, month, day)
    local weekday = (days_from_civil(year, month, day) + 4) % 7
    if weekday < 0 then
        weekday = weekday + 7
    end
    return weekday
end

---@param spec pi.CronSpec
---@param year integer
---@param month integer
---@param day integer
---@return boolean
local function day_matches(spec, year, month, day)
    if not spec.month_set[month] then
        return false
    end
    local dom_match = spec.day_set[day] == true
    local weekday = weekday_from_civil(year, month, day)
    local dow_match = spec.weekday_set[weekday] == true
    if spec.dom_star or spec.dow_star then
        return dom_match and dow_match
    end
    return dom_match or dow_match
end

---@param spec_or_expr pi.CronSpec|string
---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@return boolean
function M.match(spec_or_expr, year, month, day, hour, min)
    local spec = spec_or_expr
    if type(spec) == "string" then
        local parsed = M.parse(spec)
        if not parsed then
            return false
        end
        spec = parsed
    end
    if type(spec) ~= "table" then
        return false
    end
    if not is_finite_number(year) or not is_finite_number(month) or not is_finite_number(day) then
        return false
    end
    if not is_finite_number(hour) or not is_finite_number(min) then
        return false
    end
    if type(spec.month_set) ~= "table" or not spec.month_set[month] then
        return false
    end
    if type(spec.hour_set) ~= "table" or not spec.hour_set[hour] then
        return false
    end
    if type(spec.minute_set) ~= "table" or not spec.minute_set[min] then
        return false
    end
    local dom_match = type(spec.day_set) == "table" and spec.day_set[day] == true
    local weekday = weekday_from_civil(year, month, day)
    local dow_match = type(spec.weekday_set) == "table" and spec.weekday_set[weekday] == true
    if spec.dom_star or spec.dow_star then
        return dom_match and dow_match
    end
    return dom_match or dow_match
end

---@param provider any
---@return pi.CronTzProvider? provider
---@return string? err
local function resolve_provider(provider)
    if provider == nil then
        local ok, tz = pcall(require, "pi.tz")
        if not ok then
            return nil, "failed to load pi.tz: " .. tostring(tz)
        end
        if type(tz) ~= "table" or type(tz.get) ~= "function" then
            return nil, "pi.tz module does not provide get()"
        end
        local ok_get, got, get_err = pcall(tz.get, nil)
        if not ok_get then
            return nil, "pi.tz.get failed: " .. tostring(got)
        end
        if got == nil then
            return nil, get_err or "pi.tz.get returned nil"
        end
        provider = got
    end
    if type(provider) ~= "table" then
        return nil, "invalid timezone provider"
    end
    if type(provider.epoch_to_local) ~= "function" then
        return nil, "timezone provider missing epoch_to_local"
    end
    if type(provider.local_to_epochs) ~= "function" then
        return nil, "timezone provider missing local_to_epochs"
    end
    return provider
end

---@param spec_or_expr pi.CronSpec|string
---@param after_wall_ms number
---@param provider pi.CronTzProvider?
---@return integer? epoch_ms
---@return string? err
function M.next_after(spec_or_expr, after_wall_ms, provider)
    local spec = spec_or_expr
    if type(spec) == "string" then
        local parsed, parse_err = M.parse(spec)
        if not parsed then
            return nil, parse_err
        end
        spec = parsed
    end
    if type(spec) ~= "table" or type(spec.month_set) ~= "table" then
        return nil, "invalid cron spec"
    end
    if not is_finite_number(after_wall_ms) then
        return nil, "after_wall_ms must be a finite number"
    end
    local resolved, provider_err = resolve_provider(provider)
    if not resolved then
        return nil, provider_err
    end

    local after_sec = math.floor(after_wall_ms / 1000)
    local ok_local, local_date = pcall(resolved.epoch_to_local, after_sec)
    if not ok_local then
        return nil, "timezone provider epoch_to_local failed: " .. tostring(local_date)
    end
    if type(local_date) ~= "table" then
        return nil, "timezone provider epoch_to_local returned invalid local date"
    end
    if
        not is_finite_number(local_date.year)
        or not is_finite_number(local_date.month)
        or not is_finite_number(local_date.day)
    then
        return nil, "timezone provider epoch_to_local returned incomplete local date"
    end

    local start_days =
        days_from_civil(math.floor(local_date.year), math.floor(local_date.month), math.floor(local_date.day))

    for offset = 0, M.MAX_SEARCH_DAYS do
        local year, month, day = civil_from_days(start_days + offset)
        if day_matches(spec, year, month, day) then
            for _, hour in ipairs(spec.hours) do
                for _, minute in ipairs(spec.minutes) do
                    local ok_epochs, epochs = pcall(resolved.local_to_epochs, year, month, day, hour, minute, 0)
                    if not ok_epochs then
                        return nil, "timezone provider local_to_epochs failed: " .. tostring(epochs)
                    end
                    if type(epochs) == "table" then
                        local earliest = epochs[1]
                        if is_finite_number(earliest) then
                            local candidate_ms = earliest * 1000
                            if candidate_ms > after_wall_ms then
                                return candidate_ms
                            end
                        end
                    end
                end
            end
        end
    end

    return nil,
        string.format(
            "cron expression %q has no occurrence within 10 years after %s",
            spec.expr,
            tostring(after_wall_ms)
        )
end

return M
