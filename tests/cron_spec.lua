-- Unit tests for pi.cron — strict 5-field cron parsing, matching, and
-- next-occurrence search with an injected timezone provider.
--
-- Hermetic: pure Lua logic plus fake in-memory providers; no I/O, no system
-- clock, no timezone database, and no loop/prompt integration.

local Cron = require("pi.cron")

-- Howard Hinnant civil calendar helpers (mirrors the module, kept independent
-- so the specs test the public API rather than internals).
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

---@param days integer
---@return integer
---@return integer
---@return integer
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

--- Naive local calendar fields to epoch seconds for a fixed UTC offset.
---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@param sec integer
---@param offset_sec integer Seconds east of UTC
---@return integer
local function local_to_epoch(year, month, day, hour, min, sec, offset_sec)
    return days_from_civil(year, month, day) * 86400 + hour * 3600 + min * 60 + sec - offset_sec
end

---@param epoch integer
---@param offset_sec integer Seconds east of UTC
---@return pi.CronLocalDate
local function epoch_to_local(epoch, offset_sec)
    local local_sec = epoch + offset_sec
    local days = math.floor(local_sec / 86400)
    local rem = local_sec - days * 86400
    local hour = math.floor(rem / 3600)
    rem = rem - hour * 3600
    local min = math.floor(rem / 60)
    local sec = rem - min * 60
    local year, month, day = civil_from_days(days)
    return { year = year, month = month, day = day, hour = hour, min = min, sec = sec }
end

---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@param sec integer
---@return integer
local function utc_ms(year, month, day, hour, min, sec)
    return local_to_epoch(year, month, day, hour, min, sec, 0) * 1000
end

---@param offset_sec integer
---@return pi.CronTzProvider
local function fixed_provider(offset_sec)
    local provider = { calls = 0 }
    function provider.epoch_to_local(epoch)
        return epoch_to_local(epoch, offset_sec)
    end
    function provider.local_to_epochs(year, month, day, hour, min, sec)
        provider.calls = provider.calls + 1
        return { local_to_epoch(year, month, day, hour, min, sec, offset_sec) }
    end
    return provider
end

--- Provider with an arbitrary piecewise-constant offset function. Tries every
--- listed offset and keeps only candidates that round-trip through
--- epoch_to_local, which naturally produces empty tables for DST gaps and
--- sorted two-element tables for ambiguous fall-back local times.
---@param opts { offsets: integer[], offset_at: fun(epoch: integer): integer }
---@return pi.CronTzProvider
local function dynamic_provider(opts)
    local provider = { calls = 0 }
    function provider.epoch_to_local(epoch)
        return epoch_to_local(epoch, opts.offset_at(epoch))
    end
    function provider.local_to_epochs(year, month, day, hour, min, sec)
        provider.calls = provider.calls + 1
        local seen = {}
        local epochs = {}
        for _, offset_sec in ipairs(opts.offsets) do
            local epoch = local_to_epoch(year, month, day, hour, min, sec, offset_sec)
            local back = provider.epoch_to_local(epoch)
            if
                back.year == year
                and back.month == month
                and back.day == day
                and back.hour == hour
                and back.min == min
                and back.sec == sec
            then
                if not seen[epoch] then
                    seen[epoch] = true
                    epochs[#epochs + 1] = epoch
                end
            end
        end
        table.sort(epochs)
        return epochs
    end
    return provider
end

---@param expr any
---@param fragment? string
local function assert_parse_error(expr, fragment)
    local spec, err = Cron.parse(expr)
    assert.is_nil(spec, "expected parse failure for " .. tostring(expr))
    assert.is_string(err)
    if fragment then
        assert.is_truthy(
            err:find(fragment, 1, true),
            string.format("expected error for %s to mention %q, got %q", tostring(expr), fragment, err)
        )
    end
end

---@param value any
---@param fragment? string
local function assert_at_error(value, fragment)
    local expr, err = Cron.parse_at(value)
    assert.is_nil(expr, "expected parse_at failure for " .. tostring(value))
    assert.is_string(err)
    if fragment then
        assert.is_truthy(
            err:find(fragment, 1, true),
            string.format("expected at error for %s to mention %q, got %q", tostring(value), fragment, err)
        )
    end
end

describe("pi.cron", function()
    describe("parse and normalize", function()
        it("parses lists, ranges, steps, and a/n wildcards", function()
            local spec, err = Cron.parse("*/15 9-17/2 1,15 1-12/3 1-5")
            assert.is_nil(err)
            assert.is_truthy(spec)
            if not spec then
                return
            end
            assert.same({ 0, 15, 30, 45 }, spec.minutes)
            assert.same({ 9, 11, 13, 15, 17 }, spec.hours)
            assert.same({ 1, 15 }, spec.days)
            assert.same({ 1, 4, 7, 10 }, spec.months)
            assert.same({ 1, 2, 3, 4, 5 }, spec.weekdays)
            assert.is_true(spec.minute_set[15])
            assert.is_nil(spec.minute_set[14])
            assert.is_false(spec.dom_star)
            assert.is_false(spec.dow_star)
            assert.equals(spec.expr, spec.canonical)
            assert.equals("0,15,30,45 9,11,13,15,17 1,15 1,4,7,10 1,2,3,4,5", spec.expr)

            local a_n = Cron.parse("5/20 4/6 28/3 11/2 0/3")
            assert.is_truthy(a_n)
            if a_n then
                assert.same({ 5, 25, 45 }, a_n.minutes)
                assert.same({ 4, 10, 16, 22 }, a_n.hours)
                assert.same({ 28, 31 }, a_n.days)
                assert.same({ 11 }, a_n.months)
                assert.same({ 0, 3, 6 }, a_n.weekdays)
            end
        end)

        it("parses full wildcards and tracks leading-star flags", function()
            local spec, err = Cron.parse("* * * * *")
            assert.is_nil(err)
            assert.is_truthy(spec)
            if not spec then
                return
            end
            assert.equals(60, #spec.minutes)
            assert.equals(24, #spec.hours)
            assert.equals(31, #spec.days)
            assert.equals(12, #spec.months)
            assert.equals(7, #spec.weekdays)
            assert.is_true(spec.dom_star)
            assert.is_true(spec.dow_star)
            assert.equals("* * * * *", spec.expr)

            local dom_step = Cron.parse("0 0 */2 * 1")
            assert.is_truthy(dom_step)
            if dom_step then
                assert.is_true(dom_step.dom_star)
                assert.is_false(dom_step.dow_star)
                assert.same({ 1, 3, 5, 7, 9, 11, 13, 15, 17, 19, 21, 23, 25, 27, 29, 31 }, dom_step.days)
            end

            local dow_step = Cron.parse("0 0 * * */2")
            assert.is_truthy(dow_step)
            if dow_step then
                assert.is_true(dow_step.dom_star)
                assert.is_true(dow_step.dow_star)
                assert.same({ 0, 2, 4, 6 }, dow_step.weekdays)
            end
        end)

        it("normalizes weekday 7 to Sunday 0 and sorts/dedupes lists", function()
            local spec = Cron.parse("5,1,5,3 * * * 7")
            assert.is_truthy(spec)
            if not spec then
                return
            end
            assert.same({ 1, 3, 5 }, spec.minutes)
            assert.same({ 0 }, spec.weekdays)
            assert.is_true(spec.weekday_set[0])
            assert.is_nil(spec.weekday_set[7])
            assert.equals("1,3,5 * * * 0", spec.expr)

            local range = Cron.parse("0 0 * * 5-7")
            assert.is_truthy(range)
            if range then
                assert.same({ 0, 5, 6 }, range.weekdays)
                assert.equals("0 0 * * 0,5,6", range.expr)
            end

            local full_dow = Cron.parse("0 0 1-31 * 0-7")
            assert.is_truthy(full_dow)
            if full_dow then
                assert.is_false(full_dow.dom_star)
                assert.is_false(full_dow.dow_star)
                assert.same({ 0, 1, 2, 3, 4, 5, 6 }, full_dow.weekdays)
                assert.equals(31, #full_dow.days)
                assert.equals(7, #full_dow.weekdays)
                assert.is_truthy(full_dow.expr:find("^0 0 1,", 1))
                assert.is_truthy(full_dow.expr:find(" 0,1,2,3,4,5,6$", 1))
            end
        end)

        it("normalizes whitespace, full fields, and is deterministic/idempotent", function()
            assert.equals("0 9 * * 1,2,3,4,5", Cron.normalize(" 0\t9   * * 1-5 "))
            assert.equals("0,15,30,45 * * * *", Cron.normalize("*/15 * * * *"))
            assert.equals("* * * * *", Cron.normalize("0-59 0-23 * * *"))
            assert.equals("0 9 * * 0", Cron.normalize("0 9 * * 7"))
            assert.equals("59 * * * *", Cron.normalize("59-59 * * * *"))

            for _, expr in ipairs({
                "0 9 * * 1-5",
                "*/2 0 1,15 * 1",
                "0 0 */2 * 1",
                "0 0 * * */2",
                "0 0 1-31 * 1-5",
                "0 0 */2,3 * 1",
                "0 0 * * 0-7",
                "0 0 29 2 *",
            }) do
                local once = Cron.normalize(expr)
                assert.is_string(once)
                local twice = Cron.normalize(once)
                assert.equals(once, twice)
                local a = Cron.parse(expr)
                local b = Cron.parse(once)
                assert.is_truthy(a)
                assert.is_truthy(b)
                if a and b then
                    assert.same(a.minutes, b.minutes)
                    assert.same(a.hours, b.hours)
                    assert.same(a.days, b.days)
                    assert.same(a.months, b.months)
                    assert.same(a.weekdays, b.weekdays)
                    assert.equals(a.dom_star, b.dom_star)
                    assert.equals(a.dow_star, b.dow_star)
                end
            end

            local bad, bad_err = Cron.normalize("bad expr")
            assert.is_nil(bad)
            assert.is_string(bad_err)
        end)

        it("rejects field counts, empty input, and non-strings", function()
            assert_parse_error("", "empty")
            assert_parse_error("   \t  ", "empty")
            assert_parse_error("* * * *", "exactly 5 fields")
            assert_parse_error("* * * * * *", "exactly 5 fields")
            assert_parse_error("0 0 1 1 0 extra", "exactly 5 fields")
            assert_parse_error(nil, "string")
            assert_parse_error(42, "string")
            assert_parse_error({}, "string")
            assert_parse_error(true, "string")
        end)

        it("rejects out-of-range values with field names and indices", function()
            local cases = {
                { "60 * * * *", "minute field" },
                { "* 24 * * *", "hour field" },
                { "* * 0 * *", "day-of-month field" },
                { "* * 32 * *", "day-of-month field" },
                { "* * * 0 *", "month field" },
                { "* * * 13 *", "month field" },
                { "* * * * 8", "day-of-week field" },
                { "-1 * * * *", "minute field" },
                { "* -1 * * *", "hour field" },
                { "* * * -2 *", "month field" },
                { "* * * * -1", "day-of-week field" },
            }
            for _, case in ipairs(cases) do
                assert_parse_error(case[1], case[2])
            end
            local _, err = Cron.parse("60 * * * *")
            assert.is_truthy(err:find("minute field", 1, true))
            assert.is_truthy(err:find("(1)", 1, true))
            local _, dow_err = Cron.parse("* * * * 8")
            assert.is_truthy(dow_err:find("day-of-week field", 1, true))
            assert.is_truthy(dow_err:find("(5)", 1, true))
        end)

        it("rejects names, special tokens, malformed ranges/lists, and bad steps", function()
            local cases = {
                { "JAN * * * *", "minute field" },
                { "* * * JAN *", "month field" },
                { "* * * * MON", "day-of-week field" },
                { "* * * * L", "day-of-week field" },
                { "* * L * *", "day-of-month field" },
                { "* * W * *", "day-of-month field" },
                { "0 0 ? * *", "day-of-month field" },
                { "* * * * 5#1", "day-of-week field" },
                { "a * * * *", "minute field" },
                { "1.5 * * * *", "minute field" },
                { "+1 * * * *", "minute field" },
                { "5-1 * * * *", "minute field" },
                { "1- * * * *", "minute field" },
                { "1--2 * * * *", "minute field" },
                { "1-2-3 * * * *", "minute field" },
                { ",1 * * * *", "minute field" },
                { "1, * * * *", "minute field" },
                { "1,,2 * * * *", "minute field" },
                { "*/0 * * * *", "minute field" },
                { "*/-1 * * * *", "minute field" },
                { "*/x * * * *", "minute field" },
                { "*/ * * * *", "minute field" },
                { "1-5/0 * * * *", "minute field" },
                { "5/0 * * * *", "minute field" },
                { "1//2 * * * *", "minute field" },
                { "1-5/2/3 * * * *", "minute field" },
                { "*/2/3 * * * *", "minute field" },
                { "*/0 0 * * *", "minute field" },
                { "0 */0 * * *", "hour field" },
                { "0 0 * */0 *", "month field" },
                { "0 0 * * */0", "day-of-week field" },
            }
            for _, case in ipairs(cases) do
                assert_parse_error(case[1], case[2])
            end
        end)
    end)

    describe("parse_at", function()
        it("accepts strict HH:MM and returns canonical cron expressions", function()
            assert.equals("0 9 * * *", Cron.parse_at("09:00"))
            assert.equals("5 9 * * *", Cron.parse_at("09:05"))
            assert.equals("0 0 * * *", Cron.parse_at("00:00"))
            assert.equals("59 23 * * *", Cron.parse_at("23:59"))
            assert.equals("34 12 * * *", Cron.parse_at("12:34"))
            local expr = Cron.parse_at("07:08")
            assert.equals("8 7 * * *", expr)
            assert.is_true(Cron.match(expr, 2026, 1, 1, 7, 8))
            assert.is_false(Cron.match(expr, 2026, 1, 1, 7, 9))
        end)

        it("rejects malformed or out-of-range times", function()
            for _, value in ipairs({
                "9:00",
                "09:0",
                "9:5",
                "09:00:00",
                " 09:00",
                "09:00 ",
                "09-00",
                "09:000",
                "24:00",
                "99:00",
                "09:60",
                "12:99",
                "ab:cd",
                "",
                "0900",
            }) do
                assert_at_error(value, "at time")
            end
            assert_at_error("24:00", "hour")
            assert_at_error("09:60", "minute")
            assert_at_error(nil, "string")
            assert_at_error(900, "string")
            assert_at_error({}, "string")
        end)
    end)

    describe("match and Vixie day semantics", function()
        it("checks month, hour, minute, and weekdays from Gregorian dates", function()
            assert.is_true(Cron.match("0 9 15 1 *", 2026, 1, 15, 9, 0))
            assert.is_false(Cron.match("0 9 15 1 *", 2026, 2, 15, 9, 0))
            assert.is_false(Cron.match("0 9 15 1 *", 2026, 1, 15, 10, 0))
            assert.is_false(Cron.match("0 9 15 1 *", 2026, 1, 15, 9, 1))
            -- 2026-01-01 is Thursday (4), 2026-01-19 is Monday (1).
            assert.is_true(Cron.match("0 0 * * 4", 2026, 1, 1, 0, 0))
            assert.is_true(Cron.match("0 0 * * 1", 2026, 1, 19, 0, 0))
            assert.is_false(Cron.match("0 0 * * 1", 2026, 1, 20, 0, 0))
            assert.is_false(Cron.match("0 0 * * 0", 2026, 1, 19, 0, 0))
            -- Parsed spec tables work as well as expressions.
            local spec = Cron.parse("0 9 * * 1-5")
            assert.is_truthy(spec)
            if spec then
                assert.is_true(Cron.match(spec, 2026, 1, 19, 9, 0))
                assert.is_false(Cron.match(spec, 2026, 1, 18, 9, 0))
            end
            -- Invalid expressions are not matches.
            assert.is_false(Cron.match("not a cron", 2026, 1, 1, 0, 0))
        end)

        it("uses OR for restricted DOM and DOW, but AND when either starts with star", function()
            -- Both restricted: 15th OR Monday.
            assert.is_true(Cron.match("0 0 15 * 1", 2026, 1, 15, 0, 0)) -- Thursday, DOM matches
            assert.is_true(Cron.match("0 0 15 * 1", 2026, 1, 19, 0, 0)) -- Monday, DOW matches
            assert.is_false(Cron.match("0 0 15 * 1", 2026, 1, 20, 0, 0)) -- Tuesday, neither

            -- DOM wildcard, DOW restricted: Monday only.
            assert.is_true(Cron.match("0 0 * * 1", 2026, 1, 19, 0, 0))
            assert.is_false(Cron.match("0 0 * * 1", 2026, 1, 15, 0, 0))

            -- DOM restricted, DOW wildcard: 15th only.
            assert.is_true(Cron.match("0 0 15 * *", 2026, 1, 15, 0, 0))
            assert.is_false(Cron.match("0 0 15 * *", 2026, 1, 19, 0, 0))

            -- Both wildcards: every day.
            assert.is_true(Cron.match("* * * * *", 2026, 1, 20, 0, 0))

            -- DOM starts with `*` (step wildcard), DOW restricted: AND.
            local dom_step = Cron.parse("0 0 */2 * 1")
            assert.is_truthy(dom_step)
            if dom_step then
                assert.is_true(dom_step.dom_star)
                assert.is_true(Cron.match(dom_step, 2026, 1, 5, 0, 0)) -- Monday + odd day
                assert.is_false(Cron.match(dom_step, 2026, 1, 12, 0, 0)) -- Monday + even day
                assert.is_false(Cron.match(dom_step, 2026, 1, 15, 0, 0)) -- odd day + Thursday
            end
            local normalized = Cron.normalize("0 0 */2 * 1")
            local reparsed = Cron.parse(normalized)
            assert.is_truthy(reparsed)
            if reparsed then
                assert.is_true(reparsed.dom_star)
                assert.is_true(Cron.match(reparsed, 2026, 1, 5, 0, 0))
                assert.is_false(Cron.match(reparsed, 2026, 1, 12, 0, 0))
            end

            -- DOW starts with `*`, DOM restricted: AND.
            local dow_step = Cron.parse("0 0 15 * */2")
            assert.is_truthy(dow_step)
            if dow_step then
                assert.is_true(dow_step.dow_star)
                assert.is_true(Cron.match(dow_step, 2026, 1, 15, 0, 0)) -- Thu (4) in {0,2,4,6}
                assert.is_false(Cron.match(dow_step, 2025, 1, 15, 0, 0)) -- Wed (3) not in set
                assert.is_false(Cron.match(dow_step, 2026, 1, 19, 0, 0)) -- Monday, DOM no
            end

            -- Explicit full non-star DOM keeps Vixie OR semantics.
            local explicit_full = Cron.parse("0 0 1-31 * 1")
            assert.is_truthy(explicit_full)
            if explicit_full then
                assert.is_false(explicit_full.dom_star)
                assert.is_true(Cron.match(explicit_full, 2026, 1, 15, 0, 0))
                local full_norm = Cron.parse(Cron.normalize("0 0 1-31 * 1"))
                assert.is_truthy(full_norm)
                if full_norm then
                    assert.is_false(full_norm.dom_star)
                    assert.is_true(Cron.match(full_norm, 2026, 1, 15, 0, 0))
                end
            end
        end)

        it("handles leap years, month ends, and year boundaries", function()
            assert.is_true(Cron.match("0 0 29 2 *", 2024, 2, 29, 0, 0))
            assert.is_false(Cron.match("0 0 29 2 *", 2023, 2, 28, 0, 0))
            assert.is_false(Cron.match("0 0 29 2 *", 2100, 2, 28, 0, 0))
            assert.is_true(Cron.match("0 0 31 1 *", 2026, 1, 31, 0, 0))
            assert.is_false(Cron.match("0 0 31 2 *", 2026, 2, 28, 0, 0))
            assert.is_true(Cron.match("0 0 30 4 *", 2026, 4, 30, 0, 0))
            assert.is_true(Cron.match("59 23 31 12 *", 2026, 12, 31, 23, 59))
            assert.is_false(Cron.match("59 23 31 12 *", 2026, 12, 31, 23, 58))
            assert.is_false(Cron.match("59 23 31 12 *", 2026, 12, 30, 23, 59))
        end)
    end)

    describe("next_after", function()
        it("is strictly greater than after_wall_ms, including exact occurrences", function()
            local provider = fixed_provider(0)
            local occurrence = utc_ms(2026, 1, 1, 9, 0, 0)
            local next_day = utc_ms(2026, 1, 2, 9, 0, 0)

            assert.equals(occurrence, Cron.next_after("0 9 * * *", utc_ms(2026, 1, 1, 8, 59, 59), provider))
            assert.equals(occurrence, Cron.next_after("0 9 * * *", occurrence - 1, provider))
            assert.equals(next_day, Cron.next_after("0 9 * * *", occurrence, provider))
            assert.equals(next_day, Cron.next_after("0 9 * * *", occurrence + 1, provider))
            assert.equals(next_day, Cron.next_after("0 9 * * *", occurrence + 500, provider))

            local minute = utc_ms(2026, 1, 1, 9, 0, 0)
            assert.equals(minute, Cron.next_after("* * * * *", minute - 1, provider))
            assert.equals(minute + 60000, Cron.next_after("* * * * *", minute, provider))
            assert.equals(minute + 60000, Cron.next_after("* * * * *", minute + 1, provider))

            local spec = Cron.parse("0 9 * * *")
            assert.is_truthy(spec)
            if spec then
                assert.equals(occurrence, Cron.next_after(spec, utc_ms(2026, 1, 1, 8, 0, 0), provider))
            end
        end)

        it("respects custom local offsets, year rollover, and leap days", function()
            local shanghai = fixed_provider(8 * 3600)
            -- UTC 2026-01-01 00:30 is local 08:30; next local 09:00 is UTC 01:00.
            assert.equals(
                utc_ms(2026, 1, 1, 1, 0, 0),
                Cron.next_after("0 9 * * *", utc_ms(2026, 1, 1, 0, 30, 0), shanghai)
            )

            local india = fixed_provider(5 * 3600 + 30 * 60)
            -- Local 09:00 at +05:30 is UTC 03:30.
            assert.equals(
                utc_ms(2026, 1, 1, 3, 30, 0),
                Cron.next_after("0 9 * * *", utc_ms(2026, 1, 1, 3, 0, 0), india)
            )

            local brazil = fixed_provider(-3 * 3600)
            -- UTC 11:00 is local 08:00 at -03:00; next local 09:00 is UTC 12:00.
            assert.equals(
                utc_ms(2026, 1, 1, 12, 0, 0),
                Cron.next_after("0 9 * * *", utc_ms(2026, 1, 1, 11, 0, 0), brazil)
            )

            local new_york = fixed_provider(-5 * 3600)
            local after_new_year = local_to_epoch(2026, 12, 31, 23, 59, 0, -5 * 3600) * 1000
            local new_year = local_to_epoch(2027, 1, 1, 0, 0, 0, -5 * 3600) * 1000
            assert.equals(new_year, Cron.next_after("0 0 1 1 *", after_new_year, new_york))

            local utc = fixed_provider(0)
            assert.equals(utc_ms(2028, 2, 29, 0, 0, 0), Cron.next_after("0 0 29 2 *", utc_ms(2025, 3, 1, 0, 0, 0), utc))
            -- 2100 is not a leap year; the next Feb 29 after 2096 is 2104.
            assert.equals(utc_ms(2104, 2, 29, 0, 0, 0), Cron.next_after("0 0 29 2 *", utc_ms(2096, 3, 1, 0, 0, 0), utc))
        end)

        it("skips nonexistent local times in a DST spring-forward gap", function()
            local transition_utc = local_to_epoch(2026, 3, 8, 7, 0, 0, 0)
            local spring = dynamic_provider({
                offsets = { -5 * 3600, -4 * 3600 },
                offset_at = function(epoch)
                    if epoch < transition_utc then
                        return -5 * 3600
                    end
                    return -4 * 3600
                end,
            })

            local after_mar7 = local_to_epoch(2026, 3, 7, 2, 30, 0, -5 * 3600) * 1000
            local mar9 = local_to_epoch(2026, 3, 9, 2, 30, 0, -4 * 3600) * 1000
            assert.equals(mar9, Cron.next_after("30 2 * * *", after_mar7, spring))

            -- 01:59 EST -> 02:xx gap skipped -> 03:00 EDT.
            local before_gap = local_to_epoch(2026, 3, 8, 1, 59, 0, -5 * 3600) * 1000
            local after_gap = local_to_epoch(2026, 3, 8, 3, 0, 0, -4 * 3600) * 1000
            assert.equals(after_gap, Cron.next_after("* * * * *", before_gap, spring))
            assert.equals(60000, after_gap - before_gap)

            local after_mar8 = local_to_epoch(2026, 3, 8, 0, 0, 0, -5 * 3600) * 1000
            assert.equals(mar9, Cron.next_after("30 2 * * *", after_mar8, spring))
        end)

        it("uses only the earliest UTC epoch for a fall-back duplicate hour", function()
            local transition_utc = local_to_epoch(2026, 11, 1, 6, 0, 0, 0)
            local fall = dynamic_provider({
                offsets = { -4 * 3600, -5 * 3600 },
                offset_at = function(epoch)
                    if epoch < transition_utc then
                        return -4 * 3600
                    end
                    return -5 * 3600
                end,
            })

            local first_0130 = local_to_epoch(2026, 11, 1, 1, 30, 0, -4 * 3600) * 1000
            local second_0130 = local_to_epoch(2026, 11, 1, 1, 30, 0, -5 * 3600) * 1000
            local next_day_0130 = local_to_epoch(2026, 11, 2, 1, 30, 0, -5 * 3600) * 1000
            assert.is_true(first_0130 < second_0130)

            local after_oct31 = local_to_epoch(2026, 10, 31, 2, 0, 0, -4 * 3600) * 1000
            assert.equals(first_0130, Cron.next_after("30 1 * * *", after_oct31, fall))
            assert.equals(first_0130, Cron.next_after("30 1 * * *", first_0130 - 1, fall))

            -- Exactly at the earlier occurrence: the duplicate at the later UTC
            -- epoch is not fired; search moves to the next matching day.
            assert.equals(next_day_0130, Cron.next_after("30 1 * * *", first_0130, fall))

            -- During the second (later) ambiguous hour, the local 01:30
            -- candidate still resolves to its earlier epoch, which is already
            -- in the past, so the next occurrence is the next day.
            local during_second = local_to_epoch(2026, 11, 1, 1, 15, 0, -5 * 3600) * 1000
            assert.equals(next_day_0130, Cron.next_after("30 1 * * *", during_second, fall))

            -- Every-minute cron after 01:59 EDT goes to 02:00 EST (the repeated
            -- 01:xx hour is not replayed).
            local before_fallback = local_to_epoch(2026, 11, 1, 1, 59, 0, -4 * 3600) * 1000
            local after_fallback = local_to_epoch(2026, 11, 1, 2, 0, 0, -5 * 3600) * 1000
            assert.equals(after_fallback, Cron.next_after("* * * * *", before_fallback, fall))
        end)

        it("returns a bounded error for impossible expressions", function()
            local provider = fixed_provider(0)
            local started = os.clock()
            local got, err = Cron.next_after("0 0 31 2 *", utc_ms(2026, 1, 1, 0, 0, 0), provider)
            local elapsed = os.clock() - started
            assert.is_nil(got)
            assert.is_string(err)
            assert.is_truthy(err:find("no occurrence within 10 years", 1, true))
            assert.is_true(elapsed < 1.0)
            assert.equals(0, provider.calls)
        end)

        it("searches by day with precomputed occurrences instead of minute scanning", function()
            local provider = fixed_provider(0)
            local started = os.clock()
            local got = Cron.next_after("0 0 29 2 *", utc_ms(2025, 3, 1, 0, 0, 0), provider)
            local elapsed = os.clock() - started
            assert.equals(utc_ms(2028, 2, 29, 0, 0, 0), got)
            assert.is_true(provider.calls <= 4)
            assert.is_true(elapsed < 1.0)

            local daily = fixed_provider(0)
            assert.equals(utc_ms(2025, 3, 2, 0, 0, 0), Cron.next_after("0 0 * * *", utc_ms(2025, 3, 1, 1, 0, 0), daily))
            assert.is_true(daily.calls <= 2)
        end)

        it("rejects invalid spec, wall time, and provider inputs", function()
            local provider = fixed_provider(0)
            local got, err = Cron.next_after("not a cron", utc_ms(2026, 1, 1, 0, 0, 0), provider)
            assert.is_nil(got)
            assert.is_string(err)
            assert.is_truthy(err:find("exactly 5 fields", 1, true))

            local bad_time, time_err = Cron.next_after("* * * * *", nil, provider)
            assert.is_nil(bad_time)
            assert.is_string(time_err)
            assert.is_truthy(time_err:find("finite number", 1, true))

            local bad_provider, provider_err = Cron.next_after("* * * * *", utc_ms(2026, 1, 1, 0, 0, 0), {})
            assert.is_nil(bad_provider)
            assert.is_string(provider_err)
            assert.is_truthy(provider_err:find("epoch_to_local", 1, true))
        end)

        it("resolves pi.tz lazily when no provider is passed", function()
            local original = package.loaded["pi.tz"]
            local calls = 0
            package.loaded["pi.tz"] = {
                get = function(zone)
                    calls = calls + 1
                    assert.is_nil(zone)
                    return fixed_provider(0)
                end,
            }
            local ok, result, err = pcall(Cron.next_after, "0 9 * * *", utc_ms(2026, 1, 1, 8, 0, 0))
            package.loaded["pi.tz"] = original
            assert.is_true(ok)
            assert.is_nil(err)
            assert.equals(1, calls)
            assert.equals(utc_ms(2026, 1, 1, 9, 0, 0), result)
        end)
    end)
end)
