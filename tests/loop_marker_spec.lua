-- Unit tests for pi.loop_marker — self-paced loop instruction/marker parser and stream filter.
-- Pure Lua/hermetic: no RPC, no IO, no Neovim UI.

local Marker = require("pi.loop_marker")

local function is_valid_utf8(text)
    local i = 1
    local n = #text
    while i <= n do
        local b = text:byte(i)
        local len
        if b < 0x80 then
            len = 1
        elseif b >= 0xC2 and b <= 0xDF then
            len = 2
        elseif b >= 0xE0 and b <= 0xEF then
            len = 3
        elseif b >= 0xF0 and b <= 0xF4 then
            len = 4
        else
            return false
        end
        if i + len - 1 > n then
            return false
        end
        for k = 1, len - 1 do
            local cont = text:byte(i + k)
            if not cont or cont < 0x80 or cont > 0xBF then
                return false
            end
        end
        i = i + len
    end
    return true
end

local function stream_chunks(chunks, allow_strip)
    local out = {}
    local pending = ""
    for _, delta in ipairs(chunks) do
        local emit, new_pending = Marker.stream_filter(pending, delta)
        out[#out + 1] = emit
        pending = new_pending
    end
    out[#out + 1] = Marker.stream_finish(pending, allow_strip)
    return table.concat(out)
end

local function stream_bytes(text, allow_strip)
    local chunks = {}
    for i = 1, #text do
        chunks[#chunks + 1] = text:sub(i, i)
    end
    return stream_chunks(chunks, allow_strip)
end

describe("pi.loop_marker", function()
    describe("instruction suffix", function()
        it("defines the fixed instruction marker and suffix", function()
            assert.are.equal("<!-- pi-loop-instruction v1 -->", Marker.INSTRUCTION_MARKER)
            assert.are.equal(Marker.INSTRUCTION_MARKER, Marker.INSTRUCTION:sub(1, #Marker.INSTRUCTION_MARKER))
            assert.are.equal("\n\n" .. Marker.INSTRUCTION, Marker.INSTRUCTION_SUFFIX)
            assert.are.equal(Marker.INSTRUCTION, Marker.INSTRUCTION)
            assert.is_truthy(Marker.INSTRUCTION:find("<!-- pi-loop next=", 1, true))
            assert.is_truthy(Marker.INSTRUCTION:find("next=stop", 1, true))
            assert.is_truthy(Marker.INSTRUCTION:find("next=done", 1, true))
            assert.is_truthy(Marker.INSTRUCTION:find("s, m, h, or d", 1, true))
            assert.is_truthy(Marker.INSTRUCTION:find("200 bytes", 1, true))
            assert.is_truthy(Marker.INSTRUCTION:find("last content", 1, true))
            assert.is_truthy(Marker.INSTRUCTION:find("default interval", 1, true))
        end)

        it("appends the suffix without trimming or mutating the prompt", function()
            assert.are.equal("hello" .. Marker.INSTRUCTION_SUFFIX, Marker.append_instruction("hello"))
            assert.are.equal("  hi \n" .. Marker.INSTRUCTION_SUFFIX, Marker.append_instruction("  hi \n"))
            assert.are.equal(Marker.INSTRUCTION_SUFFIX, Marker.append_instruction(""))
        end)

        it("strips only an exact suffix match", function()
            local clean, stripped = Marker.strip_instruction("hello" .. Marker.INSTRUCTION_SUFFIX)
            assert.are.equal("hello", clean)
            assert.is_true(stripped)
            local empty, stripped_empty = Marker.strip_instruction(Marker.INSTRUCTION_SUFFIX)
            assert.are.equal("", empty)
            assert.is_true(stripped_empty)
            local bare, stripped_bare = Marker.strip_instruction(Marker.INSTRUCTION)
            assert.are.equal("", bare)
            assert.is_true(stripped_bare)
        end)

        it("leaves non-suffix, partial, middle and similar text untouched", function()
            local cases = {
                "hello",
                "",
                "hello " .. Marker.INSTRUCTION,
                "hello\n" .. Marker.INSTRUCTION,
                "hello" .. Marker.INSTRUCTION .. " trailing",
                "pre " .. Marker.INSTRUCTION_SUFFIX .. " post",
                "hello\n\n<!-- pi-loop-instruction v1 -->",
                "hello\n\n<!-- pi-loop-instruction v2 -->",
                "hello\n\n<!-- pi-loop -->",
                "hello\n\n<!-- pi-loop-instruction v1 -->\n\n",
            }
            for _, text in ipairs(cases) do
                local clean, stripped = Marker.strip_instruction(text)
                assert.are.equal(text, clean)
                assert.is_false(stripped)
            end
        end)

        it("handles non-string input unchanged", function()
            local value, stripped = Marker.strip_instruction(nil)
            assert.is_nil(value)
            assert.is_false(stripped)
            local num, num_stripped = Marker.strip_instruction(42)
            assert.are.equal(42, num)
            assert.is_false(num_stripped)
        end)
    end)

    describe("parse_duration", function()
        it("accepts positive s/m/h/d durations including decimals", function()
            assert.are.equal(1000, Marker.parse_duration("1s"))
            assert.are.equal(30000, Marker.parse_duration("30s"))
            assert.are.equal(120000, Marker.parse_duration("2m"))
            assert.are.equal(90000, Marker.parse_duration("1.5m"))
            assert.are.equal(30000, Marker.parse_duration(".5m"))
            assert.are.equal(3600000, Marker.parse_duration("1h"))
            assert.are.equal(172800000, Marker.parse_duration("2d"))
            assert.are.equal(180000, Marker.parse_duration(" 3m "))
        end)

        it("matches loop duration units and rejects invalid tokens", function()
            local invalid = {
                "",
                "   ",
                "0s",
                "0.0s",
                "0.0001s",
                "-1m",
                "+1m",
                "1w",
                "1M",
                "m",
                "1.2.3m",
                "1..m",
                "abc",
                "1",
                "1 m",
                "1e3s",
                "infm",
                "nans",
            }
            for _, token in ipairs(invalid) do
                local ms, err = Marker.parse_duration(token)
                assert.is_nil(ms, token)
                assert.is_string(err, token)
            end
            local ms, err = Marker.parse_duration(nil)
            assert.is_nil(ms)
            assert.is_string(err)
            local num_ms, num_err = Marker.parse_duration(10)
            assert.is_nil(num_ms)
            assert.is_string(num_err)
        end)
    end)

    describe("parse", function()
        it("parses a trailing delay marker", function()
            local result, err = Marker.parse("Done.\n<!-- pi-loop next=3m -->")
            assert.is_nil(err)
            assert.are.same({ action = "delay", delay_ms = 180000, reason = nil }, result)
        end)

        it("allows trailing whitespace after the marker", function()
            local result, err = Marker.parse("Done <!-- pi-loop next=90s --> \n\t")
            assert.is_nil(err)
            assert.are.equal("delay", result.action)
            assert.are.equal(90000, result.delay_ms)
        end)

        it("parses stop and done as stop", function()
            local stop, stop_err = Marker.parse("Done <!-- pi-loop next=stop -->")
            assert.is_nil(stop_err)
            assert.are.same({ action = "stop", reason = nil }, stop)
            local done, done_err = Marker.parse("Done <!-- pi-loop next=done -->")
            assert.is_nil(done_err)
            assert.are.same({ action = "stop", reason = nil }, done)
            local with_reason, reason_err = Marker.parse('Done <!-- pi-loop next=stop reason="finished" -->')
            assert.is_nil(reason_err)
            assert.are.same({ action = "stop", reason = "finished" }, with_reason)
        end)

        it("parses reasons with spaces and single quotes", function()
            local result, err = Marker.parse('Done.\n<!-- pi-loop next=3m reason="waiting for it\'s CI" -->')
            assert.is_nil(err)
            assert.are.equal("waiting for it's CI", result.reason)
            assert.are.equal("delay", result.action)
        end)

        it("accepts reason before next and flexible spacing", function()
            local result, err = Marker.parse("Done <!--  pi-loop" .. ' next=2m   reason="ok" -->')
            -- The marker prefix must match literally; a double space before pi-loop is not a marker.
            assert.is_nil(result)
            assert.are.equal("missing", err)

            local ordered, ordered_err = Marker.parse('Done <!-- pi-loop reason="ok" next=2m -->')
            assert.is_nil(ordered_err)
            assert.are.equal(120000, ordered.delay_ms)
            assert.are.equal("ok", ordered.reason)

            local spaced, spaced_err = Marker.parse('Done <!-- pi-loop\t next=2m\t reason="ok" -->')
            assert.is_nil(spaced_err)
            assert.are.equal("ok", spaced.reason)
        end)

        it("drops empty or whitespace-only reasons", function()
            local empty = assert(Marker.parse('Done <!-- pi-loop next=1m reason="" -->'))
            assert.is_nil(empty.reason)
            local spaces = assert(Marker.parse('Done <!-- pi-loop next=1m reason="   " -->'))
            assert.is_nil(spaces.reason)
        end)

        it("sanitizes single-line reasons", function()
            local result = assert(Marker.parse('Done <!-- pi-loop next=1m reason="  a\tb  " -->'))
            assert.are.equal("a b", result.reason)
        end)

        it("truncates reasons to 200 bytes on a UTF-8 boundary", function()
            local long = "a" .. string.rep("é", 150)
            local result = assert(Marker.parse('Done <!-- pi-loop next=1m reason="' .. long .. '" -->'))
            assert.are.equal("a" .. string.rep("é", 99), result.reason)
            assert.are.equal(199, #result.reason)
            assert.is_truthy(is_valid_utf8(result.reason))

            local exact = string.rep("x", 200)
            local exact_result = assert(Marker.parse('Done <!-- pi-loop next=1m reason="' .. exact .. '" -->'))
            assert.are.equal(exact, exact_result.reason)

            local over = string.rep("x", 205)
            local over_result = assert(Marker.parse('Done <!-- pi-loop next=1m reason="' .. over .. '" -->'))
            assert.are.equal(string.rep("x", 200), over_result.reason)

            local emoji = string.rep("€", 100)
            local emoji_result = assert(Marker.parse('Done <!-- pi-loop next=1m reason="' .. emoji .. '" -->'))
            assert.is_true(#emoji_result.reason <= 200)
            assert.is_truthy(is_valid_utf8(emoji_result.reason))
            assert.are.equal(string.rep("€", 66), emoji_result.reason)
        end)

        it("reports missing markers and ignores ordinary HTML comments", function()
            local cases = {
                "",
                "Done.",
                "Done.\n<!-- normal comment -->",
                "Done.\n<!-- pi-loop-other -->", -- contains the literal prefix? see next test
            }
            for i = 1, 3 do
                local result, err = Marker.parse(cases[i])
                assert.is_nil(result)
                assert.are.equal("missing", err)
            end
            local result, err = Marker.parse(cases[4])
            assert.is_nil(result)
            assert.are.equal("invalid", err)
            local ok_result, ok_err = Marker.parse("<!-- note -->\nDone <!-- pi-loop next=1m -->")
            assert.is_nil(ok_err)
            assert.are.equal(60000, ok_result.delay_ms)
        end)

        it("reports not_at_end when non-whitespace follows the marker", function()
            local result, err = Marker.parse("Done <!-- pi-loop next=3m --> trailing")
            assert.is_nil(result)
            assert.are.equal("not_at_end", err)
            local newline_result, newline_err = Marker.parse("Done <!-- pi-loop next=3m -->\nmore")
            assert.is_nil(newline_result)
            assert.are.equal("not_at_end", newline_err)
        end)

        it("reports multiple markers anywhere", function()
            local result, err = Marker.parse("<!-- pi-loop next=1m -->\n<!-- pi-loop next=2m -->")
            assert.is_nil(result)
            assert.are.equal("multiple", err)
            local earlier, earlier_err = Marker.parse("Done <!-- pi-loop next=1m --> <!-- pi-loop next=2m -->")
            assert.is_nil(earlier)
            assert.are.equal("multiple", earlier_err)
        end)

        it("reports invalid malformed markers", function()
            local cases = {
                "Done <!-- pi-loop next=3m",
                "Done <!-- pi-loop -->",
                'Done <!-- pi-loop reason="x" -->',
                "Done <!-- pi-loop next= -->",
                "Done <!-- pi-loop next=0s -->",
                "Done <!-- pi-loop next=-1m -->",
                "Done <!-- pi-loop next=1w -->",
                "Done <!-- pi-loop next=3m foo=bar -->",
                "Done <!-- pi-loop next=1m next=2m -->",
                'Done <!-- pi-loop next=1m reason="a" reason="b" -->',
                "Done <!-- pi-loop next=1m reason=unquoted -->",
                'Done <!-- pi-loop next=1m reason="unclosed -->',
                'Done <!-- pi-loop next=1m reason="a"junk -->',
                'Done <!-- pi-loop next=1m reason="line\nbreak" -->',
                "Done <!-- pi-loop\nnext=1m -->",
                "Done <!-- pi-loopnext=3m -->",
            }
            for _, text in ipairs(cases) do
                local result, err = Marker.parse(text)
                assert.is_nil(result, text)
                assert.are.equal("invalid", err, text)
            end
            local nonstring, nonstring_err = Marker.parse(nil)
            assert.is_nil(nonstring)
            assert.is_string(nonstring_err)
        end)

        it("returns a fresh result table on every parse", function()
            local first = assert(Marker.parse("Done <!-- pi-loop next=1m -->"))
            first.reason = "mutated"
            local second = assert(Marker.parse("Done <!-- pi-loop next=1m -->"))
            assert.is_nil(second.reason)
        end)
    end)

    describe("resolve_delay", function()
        it("uses a valid requested delay marked as marker", function()
            local delay, source = Marker.resolve_delay(120000, 600000, 60000, 3600000)
            assert.are.equal(120000, delay)
            assert.are.equal("marker", source)
        end)

        it("clamps requested delays to min and max", function()
            local low, low_source = Marker.resolve_delay(1000, 600000, 60000, 3600000)
            assert.are.equal(60000, low)
            assert.are.equal("clamp", low_source)
            local high, high_source = Marker.resolve_delay(99999999, 600000, 60000, 3600000)
            assert.are.equal(3600000, high)
            assert.are.equal("clamp", high_source)
        end)

        it("handles min == max", function()
            local exact, exact_source = Marker.resolve_delay(90000, 600000, 90000, 90000)
            assert.are.equal(90000, exact)
            assert.are.equal("marker", exact_source)
            local clamped, clamped_source = Marker.resolve_delay(120000, 600000, 90000, 90000)
            assert.are.equal(90000, clamped)
            assert.are.equal("clamp", clamped_source)
        end)

        it("falls back to a clamped default when requested is nil or invalid", function()
            local delay, source = Marker.resolve_delay(nil, 600000, 60000, 3600000)
            assert.are.equal(600000, delay)
            assert.are.equal("fallback", source)

            local low, low_source = Marker.resolve_delay(nil, 1000, 60000, 3600000)
            assert.are.equal(60000, low)
            assert.are.equal("fallback", low_source)

            local high, high_source = Marker.resolve_delay(nil, 99999999, 60000, 3600000)
            assert.are.equal(3600000, high)
            assert.are.equal("fallback", high_source)

            local invalid = { 0, -1, "3m", 0 / 0, math.huge, -math.huge }
            for _, requested in ipairs(invalid) do
                local d, s = Marker.resolve_delay(requested, 300000, 60000, 3600000)
                assert.are.equal(300000, d)
                assert.are.equal("fallback", s)
            end
        end)

        it("defensively normalizes invalid or reversed bounds to defaults", function()
            local delay, source = Marker.resolve_delay(1000, 600000, 3600000, 60000)
            assert.are.equal(60000, delay)
            assert.are.equal("clamp", source)

            local inside, inside_source = Marker.resolve_delay(120000, 600000, 3600000, 60000)
            assert.are.equal(120000, inside)
            assert.are.equal("marker", inside_source)

            local big, big_source = Marker.resolve_delay(5000000, 600000, 3600000, 60000)
            assert.are.equal(3600000, big)
            assert.are.equal("clamp", big_source)

            local odd_min, odd_min_source = Marker.resolve_delay(1000, 600000, -5, 3600000)
            assert.are.equal(60000, odd_min)
            assert.are.equal("clamp", odd_min_source)

            local odd_max, odd_max_source = Marker.resolve_delay(5000000, 600000, 60000, "bad")
            assert.are.equal(3600000, odd_max)
            assert.are.equal("clamp", odd_max_source)

            local bad_default, bad_default_source = Marker.resolve_delay(nil, "bad", 60000, 3600000)
            assert.are.equal(600000, bad_default)
            assert.are.equal("fallback", bad_default_source)
        end)
    end)

    describe("strip_marker", function()
        it("strips a valid trailing marker and trailing whitespace", function()
            local clean, result, err = Marker.strip_marker("Done.\n\n<!-- pi-loop next=3m -->")
            assert.is_nil(err)
            assert.are.equal("Done.", clean)
            assert.are.equal("delay", result.action)
            assert.are.equal(180000, result.delay_ms)

            local inline, inline_result, inline_err = Marker.strip_marker("Done <!-- pi-loop next=3m -->")
            assert.is_nil(inline_err)
            assert.are.equal("Done", inline)
            assert.are.equal("delay", inline_result.action)

            local only, only_result, only_err = Marker.strip_marker("<!-- pi-loop next=done -->")
            assert.is_nil(only_err)
            assert.are.equal("", only)
            assert.are.equal("stop", only_result.action)

            local spaced, spaced_result, spaced_err = Marker.strip_marker("  Done.  \n\n<!-- pi-loop next=1m -->\n\t")
            assert.is_nil(spaced_err)
            assert.are.equal("  Done.", spaced)
            assert.are.equal("delay", spaced_result.action)
        end)

        it("leaves missing, invalid, multiple and not-at-end markers untouched", function()
            local cases = {
                { "Done.", "missing" },
                { "Done <!-- note -->", "missing" },
                { "Done <!-- pi-loop nope -->", "invalid" },
                { "Done <!-- pi-loop next=3m", "invalid" },
                { "Done <!-- pi-loop next=3m --> trailing", "not_at_end" },
                { "<!-- pi-loop next=1m -->\n<!-- pi-loop next=2m -->", "multiple" },
            }
            for _, case in ipairs(cases) do
                local text, expected_err = case[1], case[2]
                local clean, result, err = Marker.strip_marker(text)
                assert.are.equal(text, clean)
                assert.is_nil(result)
                assert.are.equal(expected_err, err)
            end
            local value, result, err = Marker.strip_marker(nil)
            assert.is_nil(value)
            assert.is_nil(result)
            assert.is_string(err)
        end)
    end)

    describe("streaming helpers", function()
        it("returns empty strings for empty input", function()
            local emit, pending = Marker.stream_filter("", "")
            assert.are.equal("", emit)
            assert.are.equal("", pending)
            assert.are.equal("", Marker.stream_finish("", true))
            assert.are.equal("", Marker.stream_finish("", false))
        end)

        it("holds partial marker prefixes across byte chunks", function()
            local pending = ""
            local emit

            emit, pending = Marker.stream_filter(pending, "a")
            assert.are.equal("a", emit)
            assert.are.equal("", pending)

            emit, pending = Marker.stream_filter(pending, "<")
            assert.are.equal("", emit)
            assert.are.equal("<", pending)

            emit, pending = Marker.stream_filter(pending, "!")
            assert.are.equal("", emit)
            assert.are.equal("<!", pending)

            emit, pending = Marker.stream_filter(pending, "--")
            assert.are.equal("", emit)
            assert.are.equal("<!--", pending)

            emit, pending = Marker.stream_filter(pending, " pi")
            assert.are.equal("", emit)
            assert.are.equal("<!-- pi", pending)

            emit, pending = Marker.stream_filter(pending, "-lo")
            assert.are.equal("", emit)
            assert.are.equal("<!-- pi-lo", pending)

            emit, pending = Marker.stream_filter(pending, "op")
            assert.are.equal("", emit)
            assert.are.equal("<!-- pi-loop", pending)

            emit, pending = Marker.stream_filter(pending, " next=1m")
            assert.are.equal("", emit)
            assert.are.equal("<!-- pi-loop next=1m", pending)

            emit, pending = Marker.stream_filter(pending, " -->")
            assert.are.equal("", emit)
            assert.are.equal("<!-- pi-loop next=1m -->", pending)

            assert.are.equal("", Marker.stream_finish(pending, true))
            assert.are.equal("<!-- pi-loop next=1m -->", Marker.stream_finish(pending, false))
        end)

        it("strips a marker split at every byte boundary", function()
            local text = '<!-- pi-loop next=3m reason="waiting" -->\n'
            assert.are.equal("", stream_bytes(text, true))
            assert.are.equal(text, stream_bytes(text, false))
            for cut = 0, #text do
                local first = text:sub(1, cut)
                local rest = text:sub(cut + 1)
                local emit1, pending1 = Marker.stream_filter("", first)
                local emit2 = ""
                if rest ~= "" then
                    local next_emit
                    next_emit, pending1 = Marker.stream_filter(pending1, rest)
                    emit2 = next_emit
                end
                local tail = Marker.stream_finish(pending1, true)
                assert.are.equal("", emit1 .. emit2 .. tail, "cut=" .. cut)
            end
        end)

        it("strips marker-only streams and keeps surrounding prefix", function()
            local marker = "<!-- pi-loop next=3m -->"
            assert.are.equal("", stream_bytes(marker, true))
            assert.are.equal(marker, stream_bytes(marker, false))

            local text = "Hello\n" .. marker
            assert.are.equal("Hello\n", stream_bytes(text, true))
            assert.are.equal(text, stream_bytes(text, false))
            for cut = 0, #text do
                local emit1, pending1 = Marker.stream_filter("", text:sub(1, cut))
                local emit2 = ""
                if cut < #text then
                    local emitted
                    emitted, pending1 = Marker.stream_filter(pending1, text:sub(cut + 1))
                    emit2 = emitted
                end
                local tail = Marker.stream_finish(pending1, true)
                assert.are.equal("Hello\n", emit1 .. emit2 .. tail, "cut=" .. cut)
            end
        end)

        it("flushes a marker followed by text visibly", function()
            local text = "<!-- pi-loop next=3m --> then"
            local emit, pending = Marker.stream_filter("", text)
            assert.are.equal(text, emit)
            assert.are.equal("", pending)

            local text2 = "<!-- pi-loop next=3m -->\nmore"
            local emit1, pending1 = Marker.stream_filter("", "<!-- pi-loop next=3m -->\n")
            assert.are.equal("", emit1)
            local emit2, pending2 = Marker.stream_filter(pending1, "more")
            assert.are.equal(text2, emit2)
            assert.are.equal("", pending2)
            assert.are.equal("", Marker.stream_finish(pending2, true))
            assert.are.equal(text2, stream_bytes(text2, true))
        end)

        it("flushes non-candidate text and unrelated normal comments unchanged", function()
            local emit, pending = Marker.stream_filter("", "hello < world")
            assert.are.equal("hello < world", emit)
            assert.are.equal("", pending)

            local comment = "<!-- normal comment -->"
            local comment_emit, comment_pending = Marker.stream_filter("", comment)
            assert.are.equal(comment, comment_emit)
            assert.are.equal("", comment_pending)
            assert.are.equal(comment, stream_bytes(comment, true))

            assert.are.equal("a <!-- pi --> b", stream_bytes("a <!-- pi --> b", true))

            local text = "a <"
            local prefix_emit, prefix_pending = Marker.stream_filter("", text)
            assert.are.equal("a ", prefix_emit)
            assert.are.equal("<", prefix_pending)
            local rest_emit, rest_pending = Marker.stream_filter(prefix_pending, " b")
            assert.are.equal("< b", rest_emit)
            assert.are.equal("", rest_pending)
        end)

        it("flushes malformed and unclosed markers at finish", function()
            local unclosed = "text <!-- pi-loop next=3m"
            assert.are.equal(unclosed, stream_bytes(unclosed, true))
            assert.are.equal(unclosed, stream_bytes(unclosed, false))

            local malformed = "text <!-- pi-loop bogus -->"
            assert.are.equal(malformed, stream_bytes(malformed, true))
            assert.are.equal(malformed, stream_bytes(malformed, false))

            local trailing_lookalike = "text <!-- pi-loopless -->"
            assert.are.equal(trailing_lookalike, stream_bytes(trailing_lookalike, true))
            assert.are.equal(trailing_lookalike, stream_bytes(trailing_lookalike, false))
        end)

        it("handles multiple markers via filter and finish", function()
            local text = "<!-- pi-loop next=1m -->\n<!-- pi-loop next=2m -->"
            local emit, pending = Marker.stream_filter("", text)
            assert.are.equal("<!-- pi-loop next=1m -->\n", emit)
            assert.are.equal("<!-- pi-loop next=2m -->", pending)

            local by_bytes = stream_bytes(text, true)
            assert.are.equal("<!-- pi-loop next=1m -->\n", by_bytes)

            assert.are.equal(text, Marker.stream_finish(text, true))
            assert.are.equal(text, Marker.stream_finish(text, false))
        end)

        it("stream_finish honors allow_strip and cleans pending prefixes", function()
            assert.are.equal("", Marker.stream_finish("<!-- pi-loop next=1m -->", true))
            assert.are.equal("<!-- pi-loop next=1m -->", Marker.stream_finish("<!-- pi-loop next=1m -->", false))
            assert.are.equal("lead", Marker.stream_finish("lead \n<!-- pi-loop next=1m -->", true))
            assert.are.equal(
                "lead \n<!-- pi-loop next=1m -->",
                Marker.stream_finish("lead \n<!-- pi-loop next=1m -->", false)
            )
            assert.are.equal("plain text", Marker.stream_finish("plain text", true))
            assert.are.equal(
                "<!-- pi-loop next=1m --> tail",
                Marker.stream_finish("<!-- pi-loop next=1m --> tail", true)
            )
            assert.are.equal("<!-- pi-loop next=1m", Marker.stream_finish("<!-- pi-loop next=1m", true))
        end)
    end)
end)
