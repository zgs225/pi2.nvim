--- Pluggable timezone providers for cron/wall-clock scheduling.
---
--- Two provider families share one interface:
---
---   * the system local timezone, read on every call through `os.date` / `os.time`
---     (never by mutating `vim.env.TZ`);
---   * explicit IANA zones, parsed by a pure-Lua TZif v1/v2/v3/v4 reader from
---     `$TZDIR` (or `/usr/share/zoneinfo`).
---
--- A provider exposes:
---   `epoch_to_local(epoch_sec) -> { year, month, day, hour, min, sec }`
---   `local_to_epochs(year, month, day, hour, min, sec?) -> integer[]`
---   `offset_at(epoch_sec) -> integer` (seconds east of UTC)
---
--- `local_to_epochs` returns every UTC epoch whose local wall time equals the
--- requested fields, sorted ascending and de-duplicated: one for an ordinary
--- time, two for a fall-back repeated time, and none for a spring-forward gap.
---
--- No file I/O happens at module load: zone files are read lazily on the first
--- `get(zone)` for that zone and cached by zone name plus the resolved zoneinfo
--- root.

local M = {}

---@class pi.TzLocalFields
---@field year integer
---@field month integer
---@field day integer
---@field hour integer
---@field min integer
---@field sec integer

---@class pi.TzProvider
---@field zone string
---@field kind string
---@field epoch_to_local fun(epoch_sec: integer): pi.TzLocalFields
---@field local_to_epochs fun(year: integer, month: integer, day: integer, hour: integer, min: integer, sec?: integer): integer[]
---@field offset_at fun(epoch_sec: integer): integer

---@class pi.TzTransition
---@field [1] integer UTC epoch at which the new offset takes effect
---@field [2] integer UTC offset (seconds east) from this transition on

---@class pi.TzifHeader
---@field version string
---@field ttisgmtcnt integer
---@field ttisstdcnt integer
---@field leapcnt integer
---@field timecnt integer
---@field typecnt integer
---@field charcnt integer

---@class pi.TzifBlock
---@field transitions pi.TzTransition[]
---@field type_offsets integer[]
---@field initial_offset integer
---@field end_off integer

---@class pi.PosixRule
---@field kind "M"|"J"|"D"
---@field month? integer
---@field week? integer
---@field weekday? integer
---@field day_of_year? integer
---@field time integer

---@class pi.PosixTz
---@field std_name string
---@field std_east integer
---@field dst_name? string
---@field dst_east? integer
---@field start_rule? pi.PosixRule
---@field end_rule? pi.PosixRule

local MAX_TZIF_BYTES = 4 * 1024 * 1024
local DEFAULT_ZONEINFO = "/usr/share/zoneinfo"

---@type table<string, pi.TzProvider>
local cache = {}

---@type string?
local zoneinfo_override = nil

---@param a integer
---@param b integer
---@return integer
local function mod_floor(a, b)
    return a - math.floor(a / b) * b
end

--- Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant).
---@param year integer
---@param month integer
---@param day integer
---@return integer
local function days_from_civil(year, month, day)
    local y = year - (month <= 2 and 1 or 0)
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = month + (month > 2 and -3 or 9)
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

--- Proleptic Gregorian year, month and day from days since 1970-01-01.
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
    local m = mp + (mp < 10 and 3 or -9)
    y = y + (m <= 2 and 1 or 0)
    return y, m, d
end

---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@param sec integer
---@return integer
local function civil_utc_epoch(year, month, day, hour, min, sec)
    return days_from_civil(year, month, day) * 86400 + hour * 3600 + min * 60 + sec
end

---@param epoch integer
---@return pi.TzLocalFields
local function civil_fields_from_epoch(epoch)
    local days = math.floor(epoch / 86400)
    local rem = epoch - days * 86400
    local hour = math.floor(rem / 3600)
    rem = rem - hour * 3600
    local min = math.floor(rem / 60)
    local sec = rem - min * 60
    local y, m, d = civil_from_days(days)
    return { year = y, month = m, day = d, hour = hour, min = min, sec = sec }
end

---@param year integer
---@param month integer
---@return integer
local function days_in_month(year, month)
    if month == 2 then
        local leap = (year % 4 == 0 and year % 100 ~= 0) or year % 400 == 0
        return leap and 29 or 28
    end
    if month == 4 or month == 6 or month == 9 or month == 11 then
        return 30
    end
    return 31
end

-- ---------------------------------------------------------------------------
-- Local (libc) provider
-- ---------------------------------------------------------------------------

---@param epoch_sec integer
---@return pi.TzLocalFields
local function local_epoch_to_local(epoch_sec)
    local ok, dt = pcall(os.date, "*t", epoch_sec)
    if not ok or type(dt) ~= "table" then
        error("tz: os.date failed: " .. tostring(dt), 0)
    end
    return {
        year = dt.year,
        month = dt.month,
        day = dt.day,
        hour = dt.hour,
        min = dt.min,
        sec = dt.sec,
    }
end

--- Parse a `%z`-style UTC offset (`+HHMM`, `+HH:MM`, optional seconds).
---@param value any
---@return integer?
local function parse_utc_offset_string(value)
    if type(value) ~= "string" then
        return nil
    end
    local sign_s, hh_s, mm_s, ss_s = value:match("^([+-])(%d%d):?(%d%d):?(%d%d)$")
    if not sign_s then
        sign_s, hh_s, mm_s = value:match("^([+-])(%d%d):?(%d%d)$")
    end
    if not sign_s then
        sign_s, hh_s = value:match("^([+-])(%d%d)$")
    end
    if not sign_s then
        return nil
    end
    local hh = tonumber(hh_s)
    local mm = mm_s and tonumber(mm_s) or 0
    local ss = ss_s and tonumber(ss_s) or 0
    if not hh or not mm or not ss then
        return nil
    end
    if mm > 59 or ss > 59 then
        return nil
    end
    local sign = sign_s == "-" and -1 or 1
    local total = hh * 3600 + mm * 60 + ss
    if total == 0 then
        return 0
    end
    return sign * total
end

---@param epoch_sec integer
---@return integer
local function local_offset_at(epoch_sec)
    local ok, z = pcall(os.date, "%z", epoch_sec)
    if ok then
        local parsed = parse_utc_offset_string(z)
        if parsed ~= nil then
            return parsed
        end
    end
    if type(vim) == "table" and type(vim.fn) == "table" and type(vim.fn.strftime) == "function" then
        local ok_vim, zv = pcall(vim.fn.strftime, "%z", epoch_sec)
        if ok_vim then
            local parsed = parse_utc_offset_string(zv)
            if parsed ~= nil then
                return parsed
            end
        end
    end
    local dt = local_epoch_to_local(epoch_sec)
    local local_epoch = civil_utc_epoch(dt.year, dt.month, dt.day, dt.hour, dt.min, dt.sec)
    return local_epoch - math.floor(epoch_sec)
end

---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@param sec integer
---@return integer[]
local function local_local_to_epochs(year, month, day, hour, min, sec)
    sec = sec or 0
    local base = { year = year, month = month, day = day, hour = hour, min = min, sec = sec }
    local false_tbl = {
        year = year,
        month = month,
        day = day,
        hour = hour,
        min = min,
        sec = sec,
        isdst = false,
    }
    local true_tbl = {
        year = year,
        month = month,
        day = day,
        hour = hour,
        min = min,
        sec = sec,
        isdst = true,
    }
    local candidates = { base, false_tbl, true_tbl }
    local seen = {}
    local out = {}
    for _, tbl in ipairs(candidates) do
        local ok, t = pcall(os.time, tbl)
        if ok and type(t) == "number" then
            local ok_date, dt = pcall(os.date, "*t", t)
            if
                ok_date
                and type(dt) == "table"
                and dt.year == year
                and dt.month == month
                and dt.day == day
                and dt.hour == hour
                and dt.min == min
                and dt.sec == sec
                and not seen[t]
            then
                seen[t] = true
                out[#out + 1] = t
            end
        end
    end
    table.sort(out)
    return out
end

---@return pi.TzProvider
local function make_local_provider()
    return {
        zone = "local",
        kind = "local",
        epoch_to_local = local_epoch_to_local,
        local_to_epochs = local_local_to_epochs,
        offset_at = local_offset_at,
    }
end

---@param offset integer
---@param zone string
---@return pi.TzProvider
local function make_fixed_provider(offset, zone)
    local function epoch_to_local(epoch_sec)
        return civil_fields_from_epoch(math.floor(epoch_sec) + offset)
    end
    local function local_to_epochs(year, month, day, hour, min, sec)
        sec = sec or 0
        local candidate = civil_utc_epoch(year, month, day, hour, min, sec) - offset
        local f = epoch_to_local(candidate)
        if
            f.year == year
            and f.month == month
            and f.day == day
            and f.hour == hour
            and f.min == min
            and f.sec == sec
        then
            return { candidate }
        end
        return {}
    end
    return {
        zone = zone,
        kind = "fixed",
        epoch_to_local = epoch_to_local,
        local_to_epochs = local_to_epochs,
        offset_at = function(_)
            return offset
        end,
    }
end

-- ---------------------------------------------------------------------------
-- Zone name / root handling and bounded file reads
-- ---------------------------------------------------------------------------

---@param zone any
---@return string? name
---@return string? err
local function validate_iana_name(zone)
    if type(zone) ~= "string" then
        return nil, "tz: invalid zone: expected a string"
    end
    if zone == "" then
        return nil, "tz: invalid zone: empty name"
    end
    if zone:find("\0", 1, true) then
        return nil, "tz: invalid zone: NUL byte"
    end
    if zone:find("\\", 1, true) then
        return nil, "tz: invalid zone: backslash is not allowed"
    end
    if zone:sub(1, 1) == "/" then
        return nil, "tz: invalid zone: absolute path is not allowed"
    end
    if zone:sub(-1) == "/" then
        return nil, "tz: invalid zone: empty path segment"
    end
    local start = 1
    while true do
        local slash = zone:find("/", start, true)
        local segment = slash and zone:sub(start, slash - 1) or zone:sub(start)
        if segment == "" then
            return nil, "tz: invalid zone: empty path segment"
        end
        if segment == "." or segment == ".." then
            return nil, "tz: invalid zone: dot path segment is not allowed"
        end
        if not segment:match("^[A-Za-z0-9_+%-]+$") then
            return nil, string.format("tz: invalid zone %q: illegal character", zone)
        end
        if not slash then
            break
        end
        start = slash + 1
    end
    return zone
end

---@return string
local function zoneinfo_root()
    local root
    if zoneinfo_override and zoneinfo_override ~= "" then
        root = zoneinfo_override
    else
        local env = nil
        if type(vim) == "table" and type(vim.env) == "table" then
            env = vim.env.TZDIR
        end
        if type(env) == "string" and env ~= "" then
            root = env
        else
            root = DEFAULT_ZONEINFO
        end
    end
    if #root > 1 then
        root = root:gsub("/+$", "")
        if root == "" then
            root = "/"
        end
    end
    return root
end

---@param data string
---@param off integer 0-based byte offset
---@return integer?
local function read_u8(data, off)
    if off < 0 or off >= #data then
        return nil
    end
    return string.byte(data, off + 1)
end

---@param data string
---@param off integer 0-based byte offset
---@return integer?
local function read_u32(data, off)
    if off < 0 or off + 4 > #data then
        return nil
    end
    local b1, b2, b3, b4 = string.byte(data, off + 1, off + 4)
    if not b1 or not b2 or not b3 or not b4 then
        return nil
    end
    return b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
end

---@param data string
---@param off integer 0-based byte offset
---@return integer?
local function read_i32(data, off)
    local v = read_u32(data, off)
    if v == nil then
        return nil
    end
    if v >= 2147483648 then
        return v - 4294967296
    end
    return v
end

--- Decode a signed 64-bit big-endian integer using hi/lo 32-bit arithmetic,
--- keeping all intermediate products within Lua numbers' exact range for the
--- timestamp magnitudes TZif cares about.
---@param data string
---@param off integer 0-based byte offset
---@return integer?
local function read_i64(data, off)
    local hi = read_u32(data, off)
    local lo = read_u32(data, off + 4)
    if hi == nil or lo == nil then
        return nil
    end
    if hi >= 2147483648 then
        local inv_hi = 4294967295 - hi
        local inv_lo = 4294967295 - lo
        local mag
        if inv_lo == 4294967295 then
            -- lo == 0: +1 carries into the high word.
            mag = (inv_hi + 1) * 4294967296
        else
            mag = inv_hi * 4294967296 + (inv_lo + 1)
        end
        return -mag
    end
    return hi * 4294967296 + lo
end

---@param path string
---@return string? data
---@return string? err
local function read_file_bounded(path)
    local uv = nil
    if type(vim) == "table" then
        uv = vim.uv or vim.loop
    end
    if not uv then
        return nil, "tz: vim.uv is unavailable"
    end
    local ok_open, fd, open_err = pcall(uv.fs_open, path, "r", 438)
    if not ok_open then
        return nil, "tz: cannot open " .. path .. ": " .. tostring(fd)
    end
    if not fd then
        return nil, "tz: cannot open " .. path .. ": " .. tostring(open_err)
    end
    local function close_with(message)
        pcall(uv.fs_close, fd)
        return nil, message
    end
    local ok_stat, stat, stat_err = pcall(uv.fs_fstat, fd)
    if not ok_stat then
        return close_with("tz: cannot stat " .. path .. ": " .. tostring(stat))
    end
    if not stat then
        return close_with("tz: cannot stat " .. path .. ": " .. tostring(stat_err))
    end
    if stat.type ~= "file" then
        return close_with("tz: not a regular file: " .. path)
    end
    local size = stat.size
    if type(size) ~= "number" or size <= 0 then
        return close_with("tz: empty zone file: " .. path)
    end
    if size > MAX_TZIF_BYTES then
        return close_with("tz: zone file too large: " .. path)
    end
    local chunks = {}
    local offset = 0
    while offset < size do
        local ok_read, chunk, read_err = pcall(uv.fs_read, fd, size - offset, offset)
        if not ok_read then
            return close_with("tz: cannot read " .. path .. ": " .. tostring(chunk))
        end
        if not chunk then
            return close_with("tz: cannot read " .. path .. ": " .. tostring(read_err))
        end
        if #chunk == 0 then
            break
        end
        chunks[#chunks + 1] = chunk
        offset = offset + #chunk
    end
    pcall(uv.fs_close, fd)
    local data = table.concat(chunks)
    if #data ~= size then
        return nil, "tz: truncated read of " .. path
    end
    return data
end

-- ---------------------------------------------------------------------------
-- TZif parser
-- ---------------------------------------------------------------------------

---@param data string
---@param header_off integer 0-based offset of the "TZif" magic
---@return pi.TzifHeader? header
---@return string? err
local function parse_tzif_header(data, header_off)
    if header_off < 0 or header_off + 44 > #data then
        return nil, "tz: truncated TZif header"
    end
    if data:sub(header_off + 1, header_off + 4) ~= "TZif" then
        return nil, "tz: invalid TZif magic"
    end
    local version = data:sub(header_off + 5, header_off + 5)
    if version ~= "\0" and version ~= "2" and version ~= "3" and version ~= "4" then
        return nil, string.format("tz: unsupported TZif version %q", version)
    end
    local ttisgmtcnt = read_u32(data, header_off + 20)
    local ttisstdcnt = read_u32(data, header_off + 24)
    local leapcnt = read_u32(data, header_off + 28)
    local timecnt = read_u32(data, header_off + 32)
    local typecnt = read_u32(data, header_off + 36)
    local charcnt = read_u32(data, header_off + 40)
    if
        ttisgmtcnt == nil
        or ttisstdcnt == nil
        or leapcnt == nil
        or timecnt == nil
        or typecnt == nil
        or charcnt == nil
    then
        return nil, "tz: truncated TZif header"
    end
    return {
        version = version,
        ttisgmtcnt = ttisgmtcnt,
        ttisstdcnt = ttisstdcnt,
        leapcnt = leapcnt,
        timecnt = timecnt,
        typecnt = typecnt,
        charcnt = charcnt,
    }
end

---@param data string
---@param body_off integer 0-based offset of the block body
---@param counts pi.TzifHeader
---@param time_size integer 4 for v1, 8 for v2+
---@param leap_size integer 8 for v1, 12 for v2+
---@return integer? end_off
local function compute_block_end(data, body_off, counts, time_size, leap_size)
    if body_off < 0 or body_off > #data then
        return nil
    end
    local total = counts.timecnt * time_size
        + counts.timecnt
        + counts.typecnt * 6
        + counts.charcnt
        + counts.leapcnt * leap_size
        + counts.ttisstdcnt
        + counts.ttisgmtcnt
    if total < 0 or total > #data - body_off then
        return nil
    end
    return body_off + total
end

---@param data string
---@param body_off integer 0-based offset of the block body
---@param counts pi.TzifHeader
---@param time_size integer
---@param leap_size integer
---@return pi.TzifBlock? block
---@return string? err
local function parse_tzif_block(data, body_off, counts, time_size, leap_size)
    local end_off = compute_block_end(data, body_off, counts, time_size, leap_size)
    if end_off == nil then
        return nil, "tz: truncated TZif data block"
    end
    local times_off = body_off
    local indices_off = times_off + counts.timecnt * time_size
    local ttinfo_off = indices_off + counts.timecnt
    -- chars/leaps/std/gmt follow the ttinfo table; compute_block_end already
    -- validated their sizes, so they only need skipping here.
    local type_offsets = {} ---@type integer[]
    for i = 0, counts.typecnt - 1 do
        local p = ttinfo_off + i * 6
        local utoff = read_i32(data, p)
        if utoff == nil then
            return nil, "tz: truncated TZif ttinfo"
        end
        type_offsets[#type_offsets + 1] = utoff
    end
    local initial_offset = type_offsets[1] or 0
    local transitions = {} ---@type pi.TzTransition[]
    for i = 0, counts.timecnt - 1 do
        local p = times_off + i * time_size
        local time
        if time_size == 4 then
            time = read_i32(data, p)
        else
            time = read_i64(data, p)
        end
        if time == nil then
            return nil, "tz: truncated TZif transition"
        end
        local tidx = read_u8(data, indices_off + i)
        if tidx == nil or tidx >= counts.typecnt then
            return nil, "tz: invalid TZif transition type index"
        end
        local utoff = type_offsets[tidx + 1]
        if utoff == nil then
            return nil, "tz: invalid TZif transition type index"
        end
        transitions[#transitions + 1] = { time, utoff }
    end
    table.sort(transitions, function(a, b)
        return a[1] < b[1]
    end)
    return {
        transitions = transitions,
        type_offsets = type_offsets,
        initial_offset = initial_offset,
        end_off = end_off,
    }
end

---@param rule_str string
---@param pos integer 1-based position in rule_str
---@return integer? value signed seconds
---@return integer? next_pos
---@return string? err
local function parse_hms_at(rule_str, pos)
    local i = pos
    local sign = 1
    local c = rule_str:sub(i, i)
    if c == "+" then
        i = i + 1
    elseif c == "-" then
        sign = -1
        i = i + 1
    end
    local function scan_digits(from)
        local j = from
        while j <= #rule_str do
            local b = rule_str:byte(j)
            if b < 48 or b > 57 then
                break
            end
            j = j + 1
        end
        if j == from then
            return nil, from
        end
        return rule_str:sub(from, j - 1), j
    end
    local hh_s, ni = scan_digits(i)
    if not hh_s then
        return nil, nil, "missing hour"
    end
    local hh = tonumber(hh_s)
    if not hh then
        return nil, nil, "invalid numeric offset"
    end
    local mm, ss = 0, 0
    if rule_str:sub(ni, ni) == ":" then
        local mm_s, ni2 = scan_digits(ni + 1)
        if not mm_s then
            return nil, nil, "missing minutes"
        end
        local mm_num = tonumber(mm_s)
        if not mm_num then
            return nil, nil, "invalid numeric minutes"
        end
        mm = math.floor(mm_num)
        ni = ni2
        if rule_str:sub(ni, ni) == ":" then
            local ss_s, ni3 = scan_digits(ni + 1)
            if not ss_s then
                return nil, nil, "missing seconds"
            end
            local ss_num = tonumber(ss_s)
            if not ss_num then
                return nil, nil, "invalid numeric seconds"
            end
            ss = math.floor(ss_num)
            ni = ni3
        end
    end
    if mm > 59 or ss > 59 then
        return nil, nil, "minutes/seconds out of range"
    end
    local total = hh * 3600 + mm * 60 + ss
    if total == 0 then
        return 0, ni, nil
    end
    return sign * total, ni, nil
end

---@param s string
---@param pos integer 1-based position
---@return string? name
---@return integer? next_pos
---@return string? err
local function parse_posix_name(s, pos)
    if pos > #s then
        return nil, nil, "missing timezone name"
    end
    local c = s:sub(pos, pos)
    if c == "<" then
        local close = s:find(">", pos + 1, true)
        if not close then
            return nil, nil, "unterminated <...> name"
        end
        local name = s:sub(pos + 1, close - 1)
        if name == "" then
            return nil, nil, "empty timezone name"
        end
        return name, close + 1, nil
    end
    local rest = s:sub(pos)
    local name = rest:match("^([A-Za-z]+)")
    if not name then
        return nil, nil, "invalid timezone name"
    end
    return name, pos + #name, nil
end

---@param rule_str string
---@return pi.PosixRule? rule
---@return string? err
local function parse_posix_rule(rule_str)
    local c = rule_str:sub(1, 1)
    local rule = { kind = "D", time = 7200 } ---@type pi.PosixRule
    local rest
    if c == "M" then
        local m_s, w_s, d_s, tail = rule_str:match("^M(%d+)%.(%d+)%.(%d+)(.*)$")
        if not m_s then
            return nil, "malformed M rule"
        end
        local m, w, d = tonumber(m_s), tonumber(w_s), tonumber(d_s)
        if not m or not w or not d then
            return nil, "malformed M rule"
        end
        if m < 1 or m > 12 then
            return nil, "month out of range"
        end
        if w < 1 or w > 5 then
            return nil, "week out of range"
        end
        if d < 0 or d > 6 then
            return nil, "weekday out of range"
        end
        rule.kind = "M"
        rule.month = m
        rule.week = w
        rule.weekday = d
        rest = tail
    elseif c == "J" then
        local n_s, tail = rule_str:match("^J(%d+)(.*)$")
        if not n_s then
            return nil, "malformed J rule"
        end
        local n = tonumber(n_s)
        if not n or n < 1 or n > 365 then
            return nil, "day out of range"
        end
        rule.kind = "J"
        rule.day_of_year = n
        rest = tail
    else
        local n_s, tail = rule_str:match("^(%d+)(.*)$")
        if not n_s then
            return nil, "malformed day rule"
        end
        local n = tonumber(n_s)
        if not n or n < 0 or n > 365 then
            return nil, "day out of range"
        end
        rule.kind = "D"
        rule.day_of_year = n
        rest = tail
    end
    rule.time = 7200
    if rest ~= "" then
        if rest:sub(1, 1) ~= "/" then
            return nil, "unexpected characters in rule"
        end
        local t, next_pos, err = parse_hms_at(rest, 2)
        if t == nil or next_pos == nil then
            return nil, "invalid transition time: " .. tostring(err)
        end
        if next_pos <= #rest then
            return nil, "trailing characters in transition time"
        end
        rule.time = t
    end
    return rule, nil
end

---@param s string
---@return pi.PosixTz? tz
---@return string? err
local function parse_posix_tz(s)
    if type(s) ~= "string" or s == "" then
        return nil, "empty POSIX TZ string"
    end
    local pos = 1
    local std_name, next_pos, err = parse_posix_name(s, pos)
    if not std_name or not next_pos then
        return nil, err or "invalid standard timezone name"
    end
    pos = next_pos
    local std_val
    std_val, next_pos, err = parse_hms_at(s, pos)
    if std_val == nil or next_pos == nil then
        return nil, "invalid standard offset: " .. tostring(err)
    end
    pos = next_pos
    local std_east = -std_val
    if std_east == 0 then
        std_east = 0
    end
    local result = {
        std_name = std_name,
        std_east = std_east,
    } ---@type pi.PosixTz
    if pos > #s then
        return result, nil
    end
    local dst_name, dst_next, dst_err = parse_posix_name(s, pos)
    if not dst_name or not dst_next then
        return nil, dst_err or "invalid destination timezone name"
    end
    pos = dst_next
    local dst_east = result.std_east + 3600
    local c = s:sub(pos, pos)
    if c == "+" or c == "-" or c:match("%d") then
        local dst_val
        dst_val, next_pos, err = parse_hms_at(s, pos)
        if dst_val == nil or next_pos == nil then
            return nil, "invalid destination offset: " .. tostring(err)
        end
        dst_east = -dst_val
        if dst_east == 0 then
            dst_east = 0
        end
        pos = next_pos
    end
    result.dst_name = dst_name
    result.dst_east = dst_east
    if pos > #s then
        return result, nil
    end
    if s:sub(pos, pos) ~= "," then
        return nil, "unexpected trailing characters: " .. s:sub(pos)
    end
    pos = pos + 1
    local comma = s:find(",", pos, true)
    if not comma then
        return nil, "missing end rule"
    end
    local start_str = s:sub(pos, comma - 1)
    local end_str = s:sub(comma + 1)
    if start_str == "" or end_str == "" then
        return nil, "empty transition rule"
    end
    local start_rule, start_err = parse_posix_rule(start_str)
    if not start_rule then
        return nil, "invalid start rule: " .. tostring(start_err)
    end
    local end_rule, end_err = parse_posix_rule(end_str)
    if not end_rule then
        return nil, "invalid end rule: " .. tostring(end_err)
    end
    result.start_rule = start_rule
    result.end_rule = end_rule
    return result, nil
end

---@param rule pi.PosixRule
---@param year integer
---@return integer days
local function posix_rule_day_days(rule, year)
    if rule.kind == "M" then
        local month = rule.month or 1
        local week = rule.week or 1
        local weekday = rule.weekday or 0
        local first = days_from_civil(year, month, 1)
        local first_wday = mod_floor(first + 4, 7)
        local day = 1 + mod_floor(weekday - first_wday, 7) + (week - 1) * 7
        local dim = days_in_month(year, month)
        if day > dim then
            day = day - 7
        end
        return days_from_civil(year, month, day)
    elseif rule.kind == "J" then
        local doy = rule.day_of_year or 1
        if doy >= 60 and ((year % 4 == 0 and year % 100 ~= 0) or year % 400 == 0) then
            doy = doy + 1
        end
        return days_from_civil(year, 1, 1) + (doy - 1)
    else
        return days_from_civil(year, 1, 1) + (rule.day_of_year or 0)
    end
end

---@param rule pi.PosixRule
---@param year integer
---@param offset_east integer
---@return integer
local function posix_rule_epoch(rule, year, offset_east)
    local days = posix_rule_day_days(rule, year)
    return days * 86400 + rule.time - offset_east
end

---@param posix pi.PosixTz
---@param epoch_sec integer
---@return integer
local function posix_offset_at(posix, epoch_sec)
    if not posix.start_rule or not posix.end_rule then
        return posix.std_east
    end
    local std_east = posix.std_east
    local dst_east = posix.dst_east or (std_east + 3600)
    local local_std = epoch_sec + std_east
    local days = math.floor(local_std / 86400)
    local year = civil_from_days(days)
    local start_epoch = posix_rule_epoch(posix.start_rule, year, std_east)
    local end_epoch = posix_rule_epoch(posix.end_rule, year, dst_east)
    local in_dst
    if start_epoch < end_epoch then
        in_dst = epoch_sec >= start_epoch and epoch_sec < end_epoch
    else
        in_dst = epoch_sec >= start_epoch or epoch_sec < end_epoch
    end
    if in_dst then
        return dst_east
    end
    return std_east
end

---@param data string
---@param off integer 0-based offset just past the 64-bit block body
---@return string? footer
local function extract_footer(data, off)
    if off < 0 or off >= #data then
        return nil
    end
    if data:sub(off + 1, off + 1) ~= "\n" then
        return nil
    end
    local next_nl = data:find("\n", off + 2, true)
    if not next_nl then
        return nil
    end
    return data:sub(off + 2, next_nl - 1)
end

---@class pi.ParsedTzif
---@field transitions pi.TzTransition[]
---@field type_offsets integer[]
---@field initial_offset integer
---@field posix? pi.PosixTz

---@param data string
---@return pi.ParsedTzif? parsed
---@return string? err
local function parse_tzif(data)
    local header1, header_err = parse_tzif_header(data, 0)
    if not header1 then
        return nil, header_err
    end
    local block
    local footer = nil
    if header1.version == "\0" then
        local parsed_block, block_err = parse_tzif_block(data, 44, header1, 4, 8)
        if not parsed_block then
            return nil, block_err
        end
        block = parsed_block
    else
        local v1_end = compute_block_end(data, 44, header1, 4, 8)
        if v1_end == nil then
            return nil, "tz: truncated TZif v1 block"
        end
        local header2, header2_err = parse_tzif_header(data, v1_end)
        if not header2 then
            return nil, header2_err
        end
        if header2.version == "\0" then
            return nil, "tz: invalid TZif version in second header"
        end
        local parsed_block, block_err = parse_tzif_block(data, v1_end + 44, header2, 8, 12)
        if not parsed_block then
            return nil, block_err
        end
        block = parsed_block
        footer = extract_footer(data, parsed_block.end_off)
    end
    local posix = nil
    if footer and footer ~= "" then
        local parsed_posix, posix_err = parse_posix_tz(footer)
        if not parsed_posix then
            return nil, "tz: invalid POSIX TZ footer " .. string.format("%q", footer) .. ": " .. tostring(posix_err)
        end
        posix = parsed_posix
    end
    return {
        transitions = block.transitions,
        type_offsets = block.type_offsets,
        initial_offset = block.initial_offset,
        posix = posix,
    }
end

---@param type_offsets integer[]
---@param posix? pi.PosixTz
---@return integer[]
local function collect_offsets(type_offsets, posix)
    local seen = {}
    local out = {}
    local function add(v)
        if type(v) == "number" and not seen[v] then
            seen[v] = true
            out[#out + 1] = v
        end
    end
    for _, off in ipairs(type_offsets) do
        add(off)
    end
    if posix then
        add(posix.std_east)
        if posix.dst_east ~= nil then
            add(posix.dst_east)
        end
    end
    return out
end

---@param zone string
---@param parsed pi.ParsedTzif
---@return pi.TzProvider
local function make_tzif_provider(zone, parsed)
    local transitions = parsed.transitions
    local initial_offset = parsed.initial_offset
    local posix = parsed.posix
    local offsets = collect_offsets(parsed.type_offsets, posix)
    if #offsets == 0 then
        offsets = { initial_offset }
    end
    local last_time = #transitions > 0 and transitions[#transitions][1] or nil

    local function offset_at(epoch_sec)
        if last_time ~= nil and epoch_sec > last_time then
            if posix then
                return posix_offset_at(posix, epoch_sec)
            end
            return transitions[#transitions][2]
        end
        if #transitions == 0 then
            if posix then
                return posix_offset_at(posix, epoch_sec)
            end
            return initial_offset
        end
        local lo, hi = 1, #transitions
        local idx = nil
        while lo <= hi do
            local mid = math.floor((lo + hi) / 2)
            if transitions[mid][1] <= epoch_sec then
                idx = mid
                lo = mid + 1
            else
                hi = mid - 1
            end
        end
        if idx then
            return transitions[idx][2]
        end
        return initial_offset
    end

    local function epoch_to_local(epoch_sec)
        local local_sec = math.floor(epoch_sec) + offset_at(epoch_sec)
        return civil_fields_from_epoch(local_sec)
    end

    local function local_to_epochs(year, month, day, hour, min, sec)
        sec = sec or 0
        local base = civil_utc_epoch(year, month, day, hour, min, sec)
        local seen = {}
        local out = {}
        for _, off in ipairs(offsets) do
            local candidate = base - off
            local f = epoch_to_local(candidate)
            if
                f.year == year
                and f.month == month
                and f.day == day
                and f.hour == hour
                and f.min == min
                and f.sec == sec
            then
                if not seen[candidate] then
                    seen[candidate] = true
                    out[#out + 1] = candidate
                end
            end
        end
        table.sort(out)
        return out
    end

    return {
        zone = zone,
        kind = "tzif",
        epoch_to_local = epoch_to_local,
        local_to_epochs = local_to_epochs,
        offset_at = offset_at,
    }
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Return a timezone provider for `zone`.
---
--- `nil`, `""` and `"local"` select the system local timezone provider.
--- `"UTC"` is a fixed zero-offset provider that never touches zoneinfo.
--- Any other string is validated as a safe relative IANA zone name and parsed
--- from `$TZDIR` / `/usr/share/zoneinfo` on first use.
---@param zone? string
---@return pi.TzProvider? provider
---@return string? err
function M.get(zone)
    if zone == nil or zone == "" or zone == "local" then
        local root = zoneinfo_root()
        local key = "local\0" .. root
        local cached = cache[key]
        if cached then
            return cached
        end
        local provider = make_local_provider()
        cache[key] = provider
        return provider
    end
    if type(zone) ~= "string" then
        return nil, "tz: invalid zone: expected a string"
    end
    if zone == "UTC" then
        local root = zoneinfo_root()
        local key = "UTC\0" .. root
        local cached = cache[key]
        if cached then
            return cached
        end
        local provider = make_fixed_provider(0, "UTC")
        cache[key] = provider
        return provider
    end
    local name, name_err = validate_iana_name(zone)
    if not name then
        return nil, name_err
    end
    local root = zoneinfo_root()
    local key = name .. "\0" .. root
    local cached = cache[key]
    if cached then
        return cached
    end
    local path = root .. "/" .. name
    local data, read_err = read_file_bounded(path)
    if not data then
        return nil, read_err or ("tz: cannot read zone " .. name)
    end
    local parsed, parse_err = parse_tzif(data)
    if not parsed then
        return nil, string.format("tz: invalid zone file %s: %s", path, tostring(parse_err))
    end
    local provider = make_tzif_provider(name, parsed)
    cache[key] = provider
    return provider
end

--- Validate and normalize a zone selector. Local aliases normalize to
--- `"local"`, `"UTC"` stays `"UTC"`, and an IANA name must be lexically safe
--- and readable/parsable from the current zoneinfo root.
---@param zone? string
---@return string? normalized
---@return string? err
function M.validate_zone(zone)
    if zone == nil or zone == "" or zone == "local" then
        return "local", nil
    end
    if type(zone) ~= "string" then
        return nil, "tz: invalid zone: expected a string"
    end
    if zone == "UTC" then
        return "UTC", nil
    end
    local name, name_err = validate_iana_name(zone)
    if not name then
        return nil, name_err
    end
    local provider, get_err = M.get(name)
    if not provider then
        return nil, get_err
    end
    return name, nil
end

--- Clear the provider cache and any test zoneinfo directory override.
function M._reset()
    cache = {}
    zoneinfo_override = nil
end

--- Test hook: override the zoneinfo root (nil or `""` restores `$TZDIR` /
--- default resolution). Clears the cache so root changes are never stale.
---@param dir? string
function M._set_zoneinfo_dir(dir)
    if dir == nil or dir == "" then
        zoneinfo_override = nil
    else
        zoneinfo_override = dir
    end
    cache = {}
end

return M
