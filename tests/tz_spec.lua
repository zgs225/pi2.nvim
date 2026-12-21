-- Hermetic tests for pi.tz: the local libc provider, the fixed UTC provider,
-- zone-name validation, the pure-Lua TZif v1/v2/v3/v4 parser, POSIX TZ footer
-- rules, cache/root invalidation, and (when tzdata is installed) real-zone
-- integration checks.
--
-- Synthetic TZif fixtures are built inline and written under temp directories
-- addressed through `_set_zoneinfo_dir` or a saved/restored `TZDIR`; nothing
-- under the real zoneinfo tree is written.

local Tz = require("pi.tz")
local uv = vim.uv or vim.loop

-- ---------------------------------------------------------------------------
-- Shared helpers (civil date math, TZif fixture builder, temp paths)
-- ---------------------------------------------------------------------------

---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@param sec? integer
---@return integer
local function utc_epoch(year, month, day, hour, min, sec)
    local y = year - (month <= 2 and 1 or 0)
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = month + (month > 2 and -3 or 9)
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + hour * 3600 + min * 60 + (sec or 0)
end

---@param n integer
---@return string
local function be32(n)
    n = n % 4294967296
    local b4 = n % 256
    n = math.floor(n / 256)
    local b3 = n % 256
    n = math.floor(n / 256)
    local b2 = n % 256
    n = math.floor(n / 256)
    local b1 = n % 256
    return string.char(b1, b2, b3, b4)
end

---@param n integer
---@return string
local function be64(n)
    local hi, lo
    if n >= 0 then
        hi = math.floor(n / 4294967296)
        lo = n - hi * 4294967296
    else
        local mag = -n
        local mhi = math.floor(mag / 4294967296)
        local mlo = mag - mhi * 4294967296
        if mlo == 0 then
            lo = 0
            hi = (4294967296 - mhi) % 4294967296
        else
            lo = 4294967296 - mlo
            hi = 4294967295 - mhi
        end
    end
    return be32(hi) .. be32(lo)
end

---@class TestTzifOpts
---@field version? string
---@field transitions? table[]
---@field ttypes? table[]
---@field chars? string
---@field footer? string
---@field leapcnt? integer
---@field ttisstdcnt? integer
---@field ttisgmtcnt? integer
---@field v1? table

---@param opts TestTzifOpts
---@return table
local function counts_for(opts)
    return {
        ttisgmtcnt = opts.ttisgmtcnt or 0,
        ttisstdcnt = opts.ttisstdcnt or 0,
        leapcnt = opts.leapcnt or 0,
        timecnt = #(opts.transitions or {}),
        typecnt = #(opts.ttypes or {}),
        charcnt = #(opts.chars or ""),
    }
end

---@param version string
---@param counts table
---@return string
local function tzif_header(version, counts)
    return "TZif"
        .. version
        .. string.rep("\0", 15)
        .. be32(counts.ttisgmtcnt or 0)
        .. be32(counts.ttisstdcnt or 0)
        .. be32(counts.leapcnt or 0)
        .. be32(counts.timecnt or 0)
        .. be32(counts.typecnt or 0)
        .. be32(counts.charcnt or 0)
end

---@param opts TestTzifOpts
---@param time_size integer
---@param leap_size integer
---@return string
local function tzif_block(opts, time_size, leap_size)
    local transitions = opts.transitions or {}
    local ttypes = opts.ttypes or {}
    local chars = opts.chars or ""
    local parts = {}
    for _, tr in ipairs(transitions) do
        parts[#parts + 1] = time_size == 4 and be32(tr[1]) or be64(tr[1])
    end
    for _, tr in ipairs(transitions) do
        parts[#parts + 1] = string.char(tr[2])
    end
    for _, tt in ipairs(ttypes) do
        parts[#parts + 1] = be32(tt[1]) .. string.char(tt[2] or 0, tt[3] or 0)
    end
    parts[#parts + 1] = chars
    for _ = 1, opts.leapcnt or 0 do
        parts[#parts + 1] = string.rep("\0", leap_size)
    end
    for _ = 1, opts.ttisstdcnt or 0 do
        parts[#parts + 1] = "\0"
    end
    for _ = 1, opts.ttisgmtcnt or 0 do
        parts[#parts + 1] = "\0"
    end
    return table.concat(parts)
end

---@param opts TestTzifOpts
---@return string
local function build_tzif(opts)
    local version = opts.version or "\0"
    if version == "\0" then
        return tzif_header("\0", counts_for(opts)) .. tzif_block(opts, 4, 8)
    end
    local v1_opts = opts.v1
        or {
            transitions = {},
            ttypes = opts.ttypes,
            chars = opts.chars,
        }
    local header1 = tzif_header(version, counts_for(v1_opts))
    local body1 = tzif_block(v1_opts, 4, 8)
    local header2 = tzif_header(version, counts_for(opts))
    local body2 = tzif_block(opts, 8, 12)
    local footer = ""
    if opts.footer and opts.footer ~= "" then
        footer = "\n" .. opts.footer .. "\n"
    end
    return header1 .. body1 .. header2 .. body2 .. footer
end

---@param root string
---@param zone string
---@param data string
local function write_fixture(root, zone, data)
    local path = root .. "/" .. zone
    local parent = path:match("^(.*)/[^/]+$")
    if parent then
        vim.fn.mkdir(parent, "p")
    end
    local fd = assert(uv.fs_open(path, "w", 420))
    assert(uv.fs_write(fd, data, 0))
    assert(uv.fs_close(fd))
end

---@return string
local function real_zoneinfo_root()
    local env = vim.env.TZDIR
    if type(env) == "string" and env ~= "" then
        return env
    end
    return "/usr/share/zoneinfo"
end

---@param zone string
---@return boolean
local function real_zone_present(zone)
    local stat = uv.fs_stat(real_zoneinfo_root() .. "/" .. zone)
    return stat ~= nil and stat.type == "file"
end

-- ---------------------------------------------------------------------------
-- Specs
-- ---------------------------------------------------------------------------

describe("pi.tz", function()
    local saved_tzdir
    local saved_tz
    local temp_dirs = {}

    ---@return string
    local function new_temp_dir()
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        temp_dirs[#temp_dirs + 1] = dir
        return dir
    end

    before_each(function()
        saved_tzdir = vim.env.TZDIR
        saved_tz = vim.env.TZ
        Tz._reset()
    end)

    after_each(function()
        Tz._reset()
        vim.env.TZDIR = saved_tzdir
        vim.env.TZ = saved_tz
        for _, dir in ipairs(temp_dirs) do
            vim.fn.delete(dir, "rf")
        end
        temp_dirs = {}
    end)

    describe("local provider", function()
        it("resolves nil, empty and local aliases to one cached stateless provider", function()
            local p_nil = assert(Tz.get(nil))
            local p_empty = assert(Tz.get(""))
            local p_local = assert(Tz.get("local"))
            assert.are.equal(p_nil, p_empty)
            assert.are.equal(p_nil, p_local)
            assert.are.equal("local", p_nil.zone)
            assert.are.equal("local", Tz.validate_zone(nil))
            assert.are.equal("local", Tz.validate_zone(""))
            assert.are.equal("local", Tz.validate_zone("local"))
        end)

        it("round-trips local wall fields and offset without touching TZ", function()
            local tz_before = vim.env.TZ
            local p = assert(Tz.get("local"))
            local ts = 1700000000
            local dt = p.epoch_to_local(ts)
            assert.are.equal("number", type(dt.year))
            assert.are.equal("number", type(dt.month))
            assert.are.equal("number", type(dt.day))
            assert.are.equal("number", type(dt.hour))
            assert.are.equal("number", type(dt.min))
            assert.are.equal("number", type(dt.sec))
            assert.is_true(dt.month >= 1 and dt.month <= 12)
            assert.is_true(dt.day >= 1 and dt.day <= 31)
            assert.is_true(dt.hour >= 0 and dt.hour <= 23)
            assert.is_true(dt.min >= 0 and dt.min <= 59)
            assert.is_true(dt.sec >= 0 and dt.sec <= 59)

            local off = p.offset_at(ts)
            assert.are.equal("number", type(off))
            local as_utc = utc_epoch(dt.year, dt.month, dt.day, dt.hour, dt.min, dt.sec)
            assert.are.equal(off, as_utc - ts)

            local epochs = p.local_to_epochs(dt.year, dt.month, dt.day, dt.hour, dt.min, dt.sec)
            assert.is_true(#epochs >= 1)
            local found = false
            for i, t in ipairs(epochs) do
                if t == ts then
                    found = true
                end
                if i > 1 then
                    assert.is_true(epochs[i] > epochs[i - 1])
                end
            end
            assert.is_true(found)
            assert.are.equal(tz_before, vim.env.TZ)
        end)

        it("returns sorted unique epochs for a derived local wall time", function()
            local p = assert(Tz.get("local"))
            local ts = 1767225600
            local dt = p.epoch_to_local(ts)
            local epochs = p.local_to_epochs(dt.year, dt.month, dt.day, dt.hour, dt.min, dt.sec)
            assert.is_true(#epochs >= 1)
            for i, t in ipairs(epochs) do
                if i > 1 then
                    assert.is_true(t > epochs[i - 1])
                end
                assert.are.same(dt, p.epoch_to_local(t))
            end
        end)

        it("returns no epoch for invalid dates that libc normalizes", function()
            local p = assert(Tz.get("local"))
            assert.are.same({}, p.local_to_epochs(2026, 2, 30, 12, 0, 0))
            assert.are.same({}, p.local_to_epochs(2026, 13, 1, 0, 0, 0))
            assert.are.same({}, p.local_to_epochs(2026, 4, 31, 12, 0, 0))
        end)
    end)

    describe("UTC provider", function()
        it("uses zero offset at any epoch", function()
            local p = assert(Tz.get("UTC"))
            assert.are.equal(0, p.offset_at(0))
            assert.are.equal(0, p.offset_at(1700000000))
            assert.are.equal(0, p.offset_at(-1))
            assert.are.equal("UTC", Tz.validate_zone("UTC"))
        end)

        it("converts epochs and local fields with pure civil math", function()
            local p = assert(Tz.get("UTC"))
            assert.are.same({ year = 1970, month = 1, day = 1, hour = 0, min = 0, sec = 0 }, p.epoch_to_local(0))
            assert.are.same(
                { year = 2023, month = 11, day = 14, hour = 22, min = 13, sec = 20 },
                p.epoch_to_local(1700000000)
            )
            assert.are.same({ year = 1969, month = 12, day = 31, hour = 23, min = 59, sec = 59 }, p.epoch_to_local(-1))
            assert.are.same({ 1700000000 }, p.local_to_epochs(2023, 11, 14, 22, 13, 20))
            assert.are.same({ 0 }, p.local_to_epochs(1970, 1, 1, 0, 0, 0))
            assert.are.same({ 60 }, p.local_to_epochs(1970, 1, 1, 0, 1))
            assert.are.same({}, p.local_to_epochs(2026, 2, 30, 12, 0, 0))
            assert.are.same({}, p.local_to_epochs(2026, 1, 1, 24, 0, 0))
        end)

        it("works even when zoneinfo is missing, while explicit IANA errors clearly", function()
            local missing = new_temp_dir() .. "/zoneinfo-missing"
            vim.env.TZDIR = missing
            Tz._reset()
            local p, err = Tz.get("UTC")
            assert.is_nil(err)
            assert.is_not.is_nil(p)
            assert.are.equal(0, p.offset_at(1234567890))

            local iana, iana_err = Tz.get("America/New_York")
            assert.is_nil(iana)
            assert.is_true(type(iana_err) == "string" and #iana_err > 0)
            assert.is_true(iana_err:find("tz:", 1, true) ~= nil)
        end)
    end)

    describe("zone validation", function()
        it("rejects traversal, absolute, empty-segment and non-ASCII-safe names", function()
            local bad = {
                "/etc/passwd",
                "../etc/passwd",
                "..",
                ".",
                "America/../New_York",
                "America/./New_York",
                "America//New_York",
                "America/",
                "/UTC",
                "America\\New_York",
                "America/New York",
                "America/New_York\n",
                "America/New_York\0x",
                "America/New_York/..",
            }
            for _, zone in ipairs(bad) do
                local p, err = Tz.get(zone)
                assert.is_nil(p)
                assert.is_true(type(err) == "string" and #err > 0, "missing error for " .. zone)
                assert.is_true(err:find("tz:", 1, true) ~= nil)
                local normalized, verr = Tz.validate_zone(zone)
                assert.is_nil(normalized)
                assert.is_true(type(verr) == "string" and #verr > 0)
            end
            local p, err = Tz.get(12345)
            assert.is_nil(p)
            assert.is_true(type(err) == "string")
        end)

        it("accepts safe relative zone syntax and reports missing zone files", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            local p, err = Tz.get("Synthetic/Missing_Zone+1")
            assert.is_nil(p)
            assert.is_true(type(err) == "string" and err:find("tz:", 1, true) ~= nil)
            local normalized, verr = Tz.validate_zone("Synthetic/Missing_Zone+1")
            assert.is_nil(normalized)
            assert.is_true(type(verr) == "string")
        end)
    end)

    describe("synthetic TZif fixtures", function()
        local CHARS = "STD\0DST\0"
        local TYPES = {
            { 0, 0, 0 },
            { 3600, 1, 4 },
        }
        local T_START = utc_epoch(2026, 3, 8, 2, 0, 0)
        local T_END = utc_epoch(2026, 11, 1, 1, 0, 0)
        local TRANSITIONS = {
            { T_START, 1 },
            { T_END, 0 },
        }
        local FOOTER = "STD0DST,M3.2.0/2,M11.1.0/2"

        it("parses a v1 32-bit TZif fixture, including gap and fall-back", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            write_fixture(
                root,
                "Synthetic/V1",
                build_tzif({
                    version = "\0",
                    transitions = TRANSITIONS,
                    ttypes = TYPES,
                    chars = CHARS,
                })
            )
            local p = assert(Tz.get("Synthetic/V1"))
            assert.are.equal(0, p.offset_at(T_START - 1))
            assert.are.equal(3600, p.offset_at(T_START))
            assert.are.equal(3600, p.offset_at(T_END - 1))
            assert.are.equal(0, p.offset_at(T_END))
            assert.are.equal(0, p.offset_at(T_END + 1000))
            assert.are.same({ year = 2026, month = 3, day = 8, hour = 3, min = 0, sec = 0 }, p.epoch_to_local(T_START))
            assert.are.same({ year = 2026, month = 11, day = 1, hour = 1, min = 0, sec = 0 }, p.epoch_to_local(T_END))
            assert.are.same({}, p.local_to_epochs(2026, 3, 8, 2, 30, 0))
            local fall = p.local_to_epochs(2026, 11, 1, 1, 30, 0)
            assert.are.equal(2, #fall)
            assert.is_true(fall[1] < fall[2])
            assert.are.equal(utc_epoch(2026, 11, 1, 0, 30, 0), fall[1])
            assert.are.equal(utc_epoch(2026, 11, 1, 1, 30, 0), fall[2])
            assert.are.same({ utc_epoch(2026, 3, 8, 1, 30, 0) }, p.local_to_epochs(2026, 3, 8, 1, 30, 0))
            assert.are.same({ utc_epoch(2026, 3, 8, 2, 30, 0) }, p.local_to_epochs(2026, 3, 8, 3, 30, 0))
        end)

        it("uses the first ttinfo offset before the first transition", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            local t = utc_epoch(2026, 6, 1, 0, 0, 0)
            write_fixture(
                root,
                "Synthetic/Initial",
                build_tzif({
                    version = "\0",
                    transitions = { { t, 1 } },
                    ttypes = {
                        { 1800, 0, 0 },
                        { 7200, 1, 4 },
                    },
                    chars = CHARS,
                })
            )
            local p = assert(Tz.get("Synthetic/Initial"))
            assert.are.equal(1800, p.offset_at(t - 1))
            assert.are.equal(7200, p.offset_at(t))
            assert.are.equal(1800, p.offset_at(0))
            assert.are.same({ year = 1970, month = 1, day = 1, hour = 0, min = 30, sec = 0 }, p.epoch_to_local(0))
        end)

        it("parses a v2 64-bit fixture with negative and >32-bit transition times", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            local t_neg = -100000
            local t_big = 4294967296 + 12345
            local types = {
                { 0, 0, 0 },
                { 3600, 1, 4 },
                { -3600, 0, 0 },
            }
            local chars = "AAA\0"
            write_fixture(
                root,
                "Synthetic/V2",
                build_tzif({
                    version = "2",
                    transitions = {
                        { t_neg, 1 },
                        { t_big, 2 },
                    },
                    ttypes = types,
                    chars = chars,
                    -- Deliberately different v1 block: the parser must skip it
                    -- using the first header's counts.
                    v1 = {
                        transitions = { { 0, 0 } },
                        ttypes = { { 99999, 0, 0 } },
                        chars = chars,
                    },
                })
            )
            local p = assert(Tz.get("Synthetic/V2"))
            assert.are.equal(0, p.offset_at(t_neg - 1))
            assert.are.equal(3600, p.offset_at(t_neg))
            assert.are.equal(3600, p.offset_at(t_big - 1))
            assert.are.equal(-3600, p.offset_at(t_big))
            assert.are.equal(-3600, p.offset_at(t_big + 999999))

            local f_neg = p.epoch_to_local(t_neg)
            assert.are.equal(
                t_neg + 3600,
                utc_epoch(f_neg.year, f_neg.month, f_neg.day, f_neg.hour, f_neg.min, f_neg.sec)
            )
            local f_big = p.epoch_to_local(t_big)
            assert.are.equal(
                t_big - 3600,
                utc_epoch(f_big.year, f_big.month, f_big.day, f_big.hour, f_big.min, f_big.sec)
            )

            assert.are.same({ 1000 }, p.local_to_epochs(1970, 1, 1, 1, 16, 40))
        end)

        it("parses a v3 fixture with a northern-hemisphere POSIX footer", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            local last = utc_epoch(2026, 1, 1, 0, 0, 0)
            write_fixture(
                root,
                "Synthetic/North",
                build_tzif({
                    version = "3",
                    transitions = { { last, 0 } },
                    ttypes = {
                        { -18000, 0, 0 },
                        { -14400, 1, 4 },
                    },
                    chars = "EST\0EDT\0",
                    footer = "EST5EDT,M3.2.0,M11.1.0",
                })
            )
            local p = assert(Tz.get("Synthetic/North"))
            assert.are.equal(-18000, p.offset_at(last - 1))
            assert.are.equal(-18000, p.offset_at(last))
            assert.are.equal(-18000, p.offset_at(utc_epoch(2030, 1, 15, 12, 0, 0)))
            assert.are.equal(-14400, p.offset_at(utc_epoch(2030, 7, 15, 12, 0, 0)))

            local start_2030 = utc_epoch(2030, 3, 10, 7, 0, 0)
            local end_2030 = utc_epoch(2030, 11, 3, 6, 0, 0)
            assert.are.equal(-18000, p.offset_at(start_2030 - 1))
            assert.are.equal(-14400, p.offset_at(start_2030))
            assert.are.equal(-14400, p.offset_at(end_2030 - 1))
            assert.are.equal(-18000, p.offset_at(end_2030))
            assert.are.same({}, p.local_to_epochs(2030, 3, 10, 2, 30, 0))

            local fall = p.local_to_epochs(2030, 11, 3, 1, 30, 0)
            assert.are.equal(2, #fall)
            assert.is_true(fall[1] < fall[2])
            assert.are.equal(utc_epoch(2030, 11, 3, 5, 30, 0), fall[1])
            assert.are.equal(utc_epoch(2030, 11, 3, 6, 30, 0), fall[2])
            assert.are.equal(-14400, p.offset_at(fall[1]))
            assert.are.equal(-18000, p.offset_at(fall[2]))
            assert.are.same(
                { year = 2030, month = 7, day = 15, hour = 8, min = 0, sec = 0 },
                p.epoch_to_local(utc_epoch(2030, 7, 15, 12, 0, 0))
            )
        end)

        it("parses a v4 fixture with a southern-hemisphere POSIX footer", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            local last = utc_epoch(2026, 1, 1, 0, 0, 0)
            write_fixture(
                root,
                "Synthetic/South",
                build_tzif({
                    version = "4",
                    transitions = { { last, 0 } },
                    ttypes = {
                        { 36000, 0, 0 },
                        { 39600, 1, 5 },
                    },
                    chars = "AEST\0AEDT\0",
                    footer = "AEST-10AEDT,M10.1.0,M4.1.0/3",
                })
            )
            local p = assert(Tz.get("Synthetic/South"))
            assert.are.equal(39600, p.offset_at(utc_epoch(2030, 1, 15, 0, 0, 0)))
            assert.are.equal(36000, p.offset_at(utc_epoch(2030, 7, 15, 0, 0, 0)))

            local end_2030 = utc_epoch(2030, 4, 7, 3, 0, 0) - 39600
            local start_2030 = utc_epoch(2030, 10, 6, 2, 0, 0) - 36000
            assert.are.equal(39600, p.offset_at(end_2030 - 1))
            assert.are.equal(36000, p.offset_at(end_2030))
            assert.are.equal(36000, p.offset_at(start_2030 - 1))
            assert.are.equal(39600, p.offset_at(start_2030))

            assert.are.same({}, p.local_to_epochs(2030, 10, 6, 2, 30, 0))
            local fall = p.local_to_epochs(2030, 4, 7, 2, 30, 0)
            assert.are.equal(2, #fall)
            assert.is_true(fall[1] < fall[2])
            assert.are.equal(39600, p.offset_at(fall[1]))
            assert.are.equal(36000, p.offset_at(fall[2]))
            for _, t in ipairs(fall) do
                assert.are.same({ year = 2030, month = 4, day = 7, hour = 2, min = 30, sec = 0 }, p.epoch_to_local(t))
            end
        end)

        it("parses a fixed-offset footer with angle-bracket names and no transitions", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            write_fixture(
                root,
                "Synthetic/Fixed",
                build_tzif({
                    version = "2",
                    transitions = {},
                    ttypes = { { 28800, 0, 0 } },
                    chars = "CST\0",
                    footer = "<+08>-8",
                })
            )
            local p = assert(Tz.get("Synthetic/Fixed"))
            assert.are.equal(28800, p.offset_at(0))
            assert.are.equal(28800, p.offset_at(utc_epoch(2035, 6, 1, 0, 0, 0)))
            assert.are.same({ year = 1970, month = 1, day = 1, hour = 8, min = 0, sec = 0 }, p.epoch_to_local(0))
            assert.are.same({ utc_epoch(2026, 1, 1, 0, 0, 0) - 28800 }, p.local_to_epochs(2026, 1, 1, 0, 0, 0))
        end)

        it("supports Jn and zero-based day POSIX rules", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            write_fixture(
                root,
                "Synthetic/Julian",
                build_tzif({
                    version = "2",
                    transitions = {},
                    ttypes = TYPES,
                    chars = CHARS,
                    footer = "STD0DST,J60/2,J300/2",
                })
            )
            local p = assert(Tz.get("Synthetic/Julian"))
            local start_2026 = utc_epoch(2026, 3, 1, 2, 0, 0)
            local end_2026 = utc_epoch(2026, 10, 27, 1, 0, 0)
            assert.are.equal(0, p.offset_at(start_2026 - 1))
            assert.are.equal(3600, p.offset_at(start_2026))
            assert.are.equal(3600, p.offset_at(end_2026 - 1))
            assert.are.equal(0, p.offset_at(end_2026))
            -- Leap year: J60 still lands on March 1.
            local start_2028 = utc_epoch(2028, 3, 1, 2, 0, 0)
            assert.are.equal(0, p.offset_at(start_2028 - 1))
            assert.are.equal(3600, p.offset_at(start_2028))

            write_fixture(
                root,
                "Synthetic/DayOfYear",
                build_tzif({
                    version = "2",
                    transitions = {},
                    ttypes = TYPES,
                    chars = CHARS,
                    footer = "STD0DST,0/2,364/2",
                })
            )
            local d = assert(Tz.get("Synthetic/DayOfYear"))
            local start_n = utc_epoch(2026, 1, 1, 2, 0, 0)
            local end_n = utc_epoch(2026, 12, 31, 1, 0, 0)
            assert.are.equal(0, d.offset_at(start_n - 1))
            assert.are.equal(3600, d.offset_at(start_n))
            assert.are.equal(3600, d.offset_at(end_n - 1))
            assert.are.equal(0, d.offset_at(end_n))
        end)

        it("skips leap/std/gmt block sections before reading the footer", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            local t = utc_epoch(2026, 1, 1, 0, 0, 0)
            write_fixture(
                root,
                "Synthetic/Counts",
                build_tzif({
                    version = "2",
                    transitions = { { t, 0 } },
                    ttypes = TYPES,
                    chars = CHARS,
                    leapcnt = 1,
                    ttisstdcnt = 2,
                    ttisgmtcnt = 2,
                    footer = FOOTER,
                })
            )
            local p = assert(Tz.get("Synthetic/Counts"))
            assert.are.equal(0, p.offset_at(t - 1))
            assert.are.equal(3600, p.offset_at(utc_epoch(2030, 7, 15, 12, 0, 0)))
        end)
    end)

    describe("fixture errors", function()
        it("rejects invalid magic, unsupported versions and truncated blocks", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            write_fixture(root, "Bad/Magic", "NOPE" .. string.rep("\0", 60))
            local p, err = Tz.get("Bad/Magic")
            assert.is_nil(p)
            assert.is_true(type(err) == "string" and err:find("magic", 1, true) ~= nil)

            local counts = {
                ttisgmtcnt = 0,
                ttisstdcnt = 0,
                leapcnt = 0,
                timecnt = 1,
                typecnt = 1,
                charcnt = 4,
            }
            write_fixture(root, "Bad/TruncatedHeader", "TZif\0" .. string.rep("\0", 20))
            local p2, err2 = Tz.get("Bad/TruncatedHeader")
            assert.is_nil(p2)
            assert.is_true(type(err2) == "string" and err2:find("truncated", 1, true) ~= nil)

            write_fixture(root, "Bad/TruncatedBlock", tzif_header("\0", counts))
            local p3, err3 = Tz.get("Bad/TruncatedBlock")
            assert.is_nil(p3)
            assert.is_true(type(err3) == "string" and err3:find("truncated", 1, true) ~= nil)

            write_fixture(root, "Bad/Version", "TZif9" .. string.rep("\0", 59))
            local p4, err4 = Tz.get("Bad/Version")
            assert.is_nil(p4)
            assert.is_true(type(err4) == "string" and err4:find("version", 1, true) ~= nil)
        end)

        it("rejects a malformed POSIX footer", function()
            local root = new_temp_dir()
            Tz._set_zoneinfo_dir(root)
            write_fixture(
                root,
                "Bad/Footer",
                build_tzif({
                    version = "2",
                    transitions = {},
                    ttypes = { { 0, 0, 0 } },
                    chars = "UTC\0",
                    footer = "NOTATZ",
                })
            )
            local p, err = Tz.get("Bad/Footer")
            assert.is_nil(p)
            assert.is_true(type(err) == "string" and err:find("footer", 1, true) ~= nil)
        end)
    end)

    describe("cache and root resolution", function()
        it("reads lazily, caches by zone and root, and _reset re-reads", function()
            local root1 = new_temp_dir()
            local root2 = new_temp_dir()
            local t = utc_epoch(2026, 1, 1, 0, 0, 0)
            local function fixture(offset)
                return build_tzif({
                    version = "\0",
                    transitions = { { t, 0 } },
                    ttypes = { { offset, 0, 0 } },
                    chars = "AAA\0",
                })
            end
            write_fixture(root1, "Test/Zone", fixture(3600))
            write_fixture(root2, "Test/Zone", fixture(-3600))

            vim.env.TZDIR = new_temp_dir() .. "/absent"
            Tz._reset()
            local missing, missing_err = Tz.get("Test/Zone")
            assert.is_nil(missing)
            assert.is_true(type(missing_err) == "string")

            vim.env.TZDIR = root1
            local p1 = assert(Tz.get("Test/Zone"))
            assert.are.equal(3600, p1.offset_at(t))
            assert.are.equal(p1, Tz.get("Test/Zone"))

            -- Replacing the file must not disturb the cached provider.
            write_fixture(root1, "Test/Zone", fixture(-3600))
            assert.are.equal(p1, Tz.get("Test/Zone"))
            assert.are.equal(3600, p1.offset_at(t))

            -- Changing TZDIR changes the cache key, even without _reset.
            vim.env.TZDIR = root2
            local p2 = assert(Tz.get("Test/Zone"))
            assert.are_not.equal(p1, p2)
            assert.are.equal(-3600, p2.offset_at(t))

            -- _reset clears the cache; root1 now re-reads its updated file.
            vim.env.TZDIR = root1
            Tz._reset()
            local p3 = assert(Tz.get("Test/Zone"))
            assert.are_not.equal(p1, p3)
            assert.are.equal(-3600, p3.offset_at(t))
        end)

        it("lets _set_zoneinfo_dir override TZDIR until _reset", function()
            local root1 = new_temp_dir()
            local root2 = new_temp_dir()
            local t = utc_epoch(2026, 1, 1, 0, 0, 0)
            write_fixture(
                root1,
                "Test/Zone",
                build_tzif({
                    version = "\0",
                    transitions = { { t, 0 } },
                    ttypes = { { 3600, 0, 0 } },
                    chars = "AAA\0",
                })
            )
            write_fixture(
                root2,
                "Test/Zone",
                build_tzif({
                    version = "\0",
                    transitions = { { t, 0 } },
                    ttypes = { { -3600, 0, 0 } },
                    chars = "AAA\0",
                })
            )
            vim.env.TZDIR = root2
            Tz._set_zoneinfo_dir(root1)
            local p1 = assert(Tz.get("Test/Zone"))
            assert.are.equal(3600, p1.offset_at(t))
            Tz._reset()
            local p2 = assert(Tz.get("Test/Zone"))
            assert.are.equal(-3600, p2.offset_at(t))
        end)

        it("reuses local and UTC providers until _reset", function()
            local local1 = assert(Tz.get(nil))
            assert.are.equal(local1, Tz.get("local"))
            local utc1 = assert(Tz.get("UTC"))
            assert.are.equal(utc1, Tz.get("UTC"))
            Tz._reset()
            assert.are_not.equal(local1, Tz.get(nil))
            assert.are_not.equal(utc1, Tz.get("UTC"))
        end)
    end)

    describe("real zoneinfo integration", function()
        it("parses Asia/Shanghai as a fixed +08:00 zone", function()
            if not real_zone_present("Asia/Shanghai") then
                pending("tzdata missing: Asia/Shanghai")
                return
            end
            local p = assert(Tz.get("Asia/Shanghai"))
            assert.are.equal("Asia/Shanghai", Tz.validate_zone("Asia/Shanghai"))
            assert.are.equal(28800, p.offset_at(1767225600))
            assert.are.same(
                { year = 2026, month = 1, day = 1, hour = 8, min = 0, sec = 0 },
                p.epoch_to_local(1767225600)
            )
            assert.are.same({ 1767225600 }, p.local_to_epochs(2026, 1, 1, 8, 0, 0))
        end)

        it("handles America/New_York spring gap and fall-back repetition", function()
            if not real_zone_present("America/New_York") then
                pending("tzdata missing: America/New_York")
                return
            end
            local p = assert(Tz.get("America/New_York"))
            assert.are.equal(-18000, p.offset_at(utc_epoch(2026, 1, 15, 12, 0, 0)))
            assert.are.equal(-14400, p.offset_at(utc_epoch(2026, 7, 15, 12, 0, 0)))
            assert.are.same({}, p.local_to_epochs(2026, 3, 8, 2, 30, 0))

            local fall = p.local_to_epochs(2026, 11, 1, 1, 30, 0)
            assert.are.equal(2, #fall)
            assert.is_true(fall[1] < fall[2])
            assert.are.equal(utc_epoch(2026, 11, 1, 5, 30, 0), fall[1])
            assert.are.equal(utc_epoch(2026, 11, 1, 6, 30, 0), fall[2])
            assert.are.equal(-14400, p.offset_at(fall[1]))
            assert.are.equal(-18000, p.offset_at(fall[2]))
            for _, t in ipairs(fall) do
                assert.are.same({ year = 2026, month = 11, day = 1, hour = 1, min = 30, sec = 0 }, p.epoch_to_local(t))
            end
        end)

        it("handles Europe/London DST transitions", function()
            if not real_zone_present("Europe/London") then
                pending("tzdata missing: Europe/London")
                return
            end
            local p = assert(Tz.get("Europe/London"))
            assert.are.equal(0, p.offset_at(utc_epoch(2026, 1, 15, 12, 0, 0)))
            assert.are.equal(3600, p.offset_at(utc_epoch(2026, 7, 15, 12, 0, 0)))
            assert.are.same({}, p.local_to_epochs(2026, 3, 29, 1, 30, 0))

            local fall = p.local_to_epochs(2026, 10, 25, 1, 30, 0)
            assert.are.equal(2, #fall)
            assert.is_true(fall[1] < fall[2])
            assert.are.equal(3600, p.offset_at(fall[1]))
            assert.are.equal(0, p.offset_at(fall[2]))
            for _, t in ipairs(fall) do
                assert.are.same({ year = 2026, month = 10, day = 25, hour = 1, min = 30, sec = 0 }, p.epoch_to_local(t))
            end
        end)

        it("keeps UTC as a fixed zero-offset zone", function()
            if not real_zone_present("UTC") then
                pending("tzdata missing: UTC")
                return
            end
            local p = assert(Tz.get("UTC"))
            assert.are.equal(0, p.offset_at(0))
            assert.are.same({ year = 1970, month = 1, day = 1, hour = 0, min = 0, sec = 0 }, p.epoch_to_local(0))
            assert.are.same({ 1700000000 }, p.local_to_epochs(2023, 11, 14, 22, 13, 20))
        end)
    end)
end)
