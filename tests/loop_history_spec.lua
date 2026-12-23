-- Unit tests for pi.loop_history (append-only ledger, folded read, compaction).
-- Hermetic: every case runs against a temp base dir via _set_base_dir/_reset.

local H = require("pi.loop_history")

local uv = vim.uv or vim.loop
local KEY = "0123456789abcdef"
local KEY2 = "fedcba9876543210"

---@param dir string
---@param key string
---@return string
local function path_of(dir, key)
    return dir .. "/" .. key .. ".jsonl"
end

---@param dir string
---@param key string
---@return string?
local function read_raw(dir, key)
    local path = path_of(dir, key)
    local ok_open, fd = pcall(uv.fs_open, path, "r", 438)
    if not ok_open or not fd then
        return nil
    end
    local ok_stat, st = pcall(uv.fs_fstat, fd)
    local data = nil
    if ok_stat and type(st) == "table" then
        local ok_read, content = pcall(uv.fs_read, fd, st.size, 0)
        if ok_read and type(content) == "string" then
            data = content
        end
    end
    pcall(uv.fs_close, fd)
    return data
end

---@param path string
---@param body string
local function write_file(path, body)
    local dir = path:match("^(.*)/[^/]+$")
    if dir and dir ~= "" then
        vim.fn.mkdir(dir, "p")
    end
    local fd = assert(uv.fs_open(path, "w", 420))
    local offset = 0
    while offset < #body do
        local written = uv.fs_write(fd, body:sub(offset + 1), offset)
        assert.is_true(type(written) == "number" and written > 0)
        offset = offset + written
    end
    uv.fs_close(fd)
end

---@param dir string
---@param key string
---@param body string
local function write_raw(dir, key, body)
    write_file(path_of(dir, key), body)
end

---@param body string?
---@return table[]
local function decode_lines(body)
    local lines = {}
    if type(body) ~= "string" then
        return lines
    end
    for raw in body:gmatch("[^\n]+") do
        local ok, decoded = pcall(vim.json.decode, raw)
        if ok and type(decoded) == "table" then
            lines[#lines + 1] = decoded
        end
    end
    return lines
end

describe("pi.loop_history", function()
    local dir
    local saved_loop_store

    before_each(function()
        H._reset()
        dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        H._set_base_dir(dir)
        saved_loop_store = package.loaded["pi.loop_store"]
        package.loaded["pi.loop_store"] = nil
    end)

    after_each(function()
        package.loaded["pi.loop_store"] = saved_loop_store
        H._set_base_dir(nil)
        H._reset()
        if dir then
            vim.fn.delete(dir, "rf")
        end
    end)

    it("exposes the version and caps constants", function()
        assert.are.equal(1, H.VERSION)
        assert.are.equal(200, H.MAX_ROUNDS)
        assert.are.equal(500, H.MAX_EVENTS)
    end)

    it("uses the configured temp base dir and restores it with nil", function()
        assert.are.equal(dir, H.base_dir())
        H._set_base_dir(nil)
        assert.is_true(H.base_dir() ~= dir)
        H._set_base_dir(dir)
        assert.are.equal(dir, H.base_dir())
    end)

    it("records loop_meta and merges repeated metadata by loop id", function()
        assert.is_true(H.record_loop_meta(KEY, {
            id = "loop1",
            title = "First",
            prompt_source = "literal",
            context = "fresh",
            created_at = 1000,
        }))
        assert.is_true(H.record_loop_meta(KEY, { loop_id = "loop1", title = "Updated" }))

        local r = H.read(KEY)
        assert.are.equal("loop1", r.loops.loop1.id)
        assert.are.equal("Updated", r.loops.loop1.title)
        assert.are.equal("literal", r.loops.loop1.prompt_source)
        assert.are.equal("fresh", r.loops.loop1.context)
        assert.are.equal(1000, r.loops.loop1.created_at)

        local lines = decode_lines(read_raw(dir, KEY))
        assert.are.equal(2, #lines)
        assert.are.equal("loop_meta", lines[1].type)
        assert.are.equal(1, lines[1].v)
        assert.are.equal("loop1", lines[1].loop_id)
        assert.are.equal("First", lines[1].title)
    end)

    it("merges round_started into round_settled without started clearing settled data", function()
        assert.is_true(H.record_round_started(KEY, {
            loop_id = "loop1",
            iteration = 1,
            title = "Round 1",
            started_at = 1000,
            round_session_id = "s1",
            round_session_file = "/tmp/s1.jsonl",
        }))
        local r = H.read(KEY)
        local round = r.rounds.loop1[1]
        assert.are.equal("running", round.status)
        assert.are.equal("Round 1", round.title)
        assert.are.equal(1000, round.started_at)
        assert.are.equal("s1", round.round_session_id)
        assert.are.equal("/tmp/s1.jsonl", round.round_session_file)

        assert.is_true(H.record_round_settled(KEY, {
            loop_id = "loop1",
            iteration = 1,
            status = "completed",
            settled_at = 2000,
            duration_ms = 1000,
            headline = "Done",
            excerpt = "All done.",
            usage = { input = 10, output = 20 },
        }))
        r = H.read(KEY)
        assert.are.equal(1, #r.rounds.loop1)
        round = r.rounds.loop1[1]
        assert.are.equal("completed", round.status)
        assert.are.equal("Round 1", round.title)
        assert.are.equal(1000, round.started_at)
        assert.are.equal(2000, round.settled_at)
        assert.are.equal(1000, round.duration_ms)
        assert.are.equal("Done", round.headline)
        assert.are.equal("All done.", round.excerpt)
        assert.are.same({ input = 10, output = 20 }, round.usage)

        -- A replayed/late started line must not clear settled fields.
        assert.is_true(H.record_round_started(KEY, { loop_id = "loop1", iteration = 1, started_at = 1000 }))
        r = H.read(KEY)
        round = r.rounds.loop1[1]
        assert.are.equal("completed", round.status)
        assert.are.equal(2000, round.settled_at)
        assert.are.equal("Done", round.headline)
    end)

    it("records backfilled rounds as started+settled with backfilled=true", function()
        assert.is_true(H.record_backfilled_round(KEY, {
            loop_id = "loop1",
            iteration = 2,
            status = "completed",
            started_at = 3000,
            settled_at = 4000,
            duration_ms = 1000,
            title = "Old",
            headline = "Old done",
            excerpt = "old",
            usage = { x = 1 },
        }))
        assert.is_true(H.record_backfilled_round(KEY, {
            loop_id = "loop2",
            iteration = 1,
            started_at = 1,
            settled_at = 2,
        }))

        local r = H.read(KEY)
        assert.are.equal(1, #r.rounds.loop1)
        assert.are.equal(2, r.rounds.loop1[1].iteration)
        local round = r.rounds.loop1[1]
        assert.are.equal("completed", round.status)
        assert.is_true(round.backfilled)
        assert.are.equal(3000, round.started_at)
        assert.are.equal(4000, round.settled_at)
        assert.are.equal("Old", round.title)
        assert.are.equal("Old done", round.headline)
        assert.are.same({ x = 1 }, round.usage)

        local defaulted = H.read(KEY).rounds.loop2[1]
        assert.are.equal("completed", defaulted.status)
        assert.is_true(defaulted.backfilled)

        local lines = decode_lines(read_raw(dir, KEY))
        assert.are.equal("round_started", lines[#lines - 1].type)
        assert.are.equal("round_settled", lines[#lines].type)
        assert.is_true(lines[#lines].backfilled)
    end)

    it("orders events by at, dedupes ids and defaults at/severity/message/id", function()
        assert.is_true(H.record_event(KEY, {
            loop_id = "loop1",
            kind = "round_started",
            message = "second",
            at = 200,
            severity = "ok",
            id = "e2",
            iteration = 2,
            session_id = "s1",
            title = "T",
        }))
        assert.is_true(H.record_event(KEY, {
            loop_id = "loop1",
            kind = "round_settled",
            message = "first",
            at = 100,
            id = "e1",
        }))
        assert.is_true(H.record_event(KEY, {
            loop_id = "loop2",
            kind = "ping",
            message = 42,
            at = 150,
            id = "e3",
        }))
        assert.is_true(H.record_event(KEY, {
            loop_id = "loop1",
            kind = "dup",
            message = "dupe",
            at = 300,
            id = "e1",
        }))

        local r = H.read(KEY)
        assert.are.equal(2, #r.events.loop1)
        assert.are.equal("e1", r.events.loop1[1].id)
        assert.are.equal(100, r.events.loop1[1].at)
        assert.are.equal("info", r.events.loop1[1].severity)
        assert.are.equal("e2", r.events.loop1[2].id)
        assert.are.equal(200, r.events.loop1[2].at)
        assert.are.equal("ok", r.events.loop1[2].severity)
        assert.are.equal(2, r.events.loop1[2].iteration)
        assert.are.equal("s1", r.events.loop1[2].session_id)
        assert.are.equal("T", r.events.loop1[2].title)
        assert.are.equal(1, #r.events.loop2)
        assert.are.equal("42", r.events.loop2[1].message)
        assert.are.equal("info", r.events.loop2[1].severity)

        assert.is_true(H.record_event(KEY, { loop_id = "loop3", kind = "note", message = "auto" }))
        assert.is_true(H.record_event(KEY, { loop_id = "loop3", kind = "note", message = "auto2", id = "" }))
        r = H.read(KEY)
        local generated = r.events.loop3
        assert.are.equal(2, #generated)
        assert.is_true(type(generated[1].at) == "number")
        assert.is_true(generated[1].id:match("^loop3:note:") ~= nil)
        assert.is_true(generated[1].id ~= generated[2].id)
        assert.are.equal("info", generated[1].severity)
    end)

    it("updates loop metadata with loop_closed fields", function()
        assert.is_true(H.record_loop_meta(KEY, { id = "loop1", title = "Original" }))
        assert.is_true(H.record_loop_closed(KEY, {
            loop_id = "loop1",
            closed_at = 5000,
            close_reason = "until",
            state = "closed",
            title = "Closed title",
        }))
        assert.is_true(H.record_loop_closed(KEY, {
            loop_id = "loop2",
            closed_at = 6000,
            close_reason = "max",
            state = "closed",
        }))
        local r = H.read(KEY)
        assert.are.equal(5000, r.loops.loop1.closed_at)
        assert.are.equal("until", r.loops.loop1.close_reason)
        assert.are.equal("closed", r.loops.loop1.state)
        assert.are.equal("Closed title", r.loops.loop1.title)
        assert.are.equal("loop2", r.loops.loop2.id)
        assert.are.equal(6000, r.loops.loop2.closed_at)
        assert.are.equal("max", r.loops.loop2.close_reason)
    end)

    it("caps rounds per loop at MAX_ROUNDS keeping the latest iterations", function()
        for i = 1, 210 do
            assert.is_true(H.record_round_started(KEY, { loop_id = "rl", iteration = i, started_at = i }))
        end
        local r = H.read(KEY)
        assert.are.equal(H.MAX_ROUNDS, #r.rounds.rl)
        assert.are.equal(210, r.rounds.rl[1].iteration)
        assert.are.equal(11, r.rounds.rl[#r.rounds.rl].iteration)
        assert.are.equal("running", r.rounds.rl[1].status)
        for i = 2, #r.rounds.rl do
            assert.is_true(r.rounds.rl[i - 1].iteration > r.rounds.rl[i].iteration)
        end
    end)

    it("keeps only the last MAX_EVENTS globally while preserving ascending order", function()
        for i = 1, 510 do
            assert.is_true(H.record_event(KEY, {
                loop_id = "el",
                kind = "k",
                message = "m" .. tostring(i),
                at = i,
                id = "g" .. tostring(i),
            }))
        end
        local r = H.read(KEY)
        assert.are.equal(H.MAX_EVENTS, #r.events.el)
        assert.are.equal(11, r.events.el[1].at)
        assert.are.equal(510, r.events.el[#r.events.el].at)
        for i = 2, #r.events.el do
            assert.is_true(r.events.el[i].at >= r.events.el[i - 1].at)
        end
    end)

    it("ignores bad JSON lines, non-tables, unknown types and truncated lines", function()
        local body = table.concat({
            '{"type":"loop_meta","v":1,"loop_id":"bad","title":"Good"}',
            "not json",
            "[]",
            '{"type":"bogus","v":1}',
            '{"type":"event","v":1,"id":"x","at":1,"loop_id":"bad","kind":"k","severity":"info","message":"ok"}',
            '{"type":"event","v":1,"id":"y","at":2,"loop_id":"bad"',
        }, "\n") .. "\n"
        write_raw(dir, KEY, body)

        local r = H.read(KEY)
        assert.are.equal("Good", r.loops.bad.title)
        assert.are.equal(1, #r.events.bad)
        assert.are.equal("x", r.events.bad[1].id)

        local missing = H.read(KEY2)
        assert.are.same({ loops = {}, rounds = {}, events = {} }, {
            loops = missing.loops,
            rounds = missing.rounds,
            events = missing.events,
        })
        assert.is_false(missing.truncated.bytes)
        assert.is_false(missing.truncated.rounds)
        assert.is_false(missing.truncated.events)
        assert.are.equal(0, missing.truncated.rounds_dropped)
        assert.are.equal(0, missing.truncated.events_dropped)
        assert.is_nil(H.read("bad key"))
        assert.has_no.errors(function()
            H.read("bad key")
        end)
    end)

    it("reads only the last 4 MiB of a large file and still parses cleanly", function()
        local message = string.rep("x", 800)
        local lines = {}
        for i = 1, 5000 do
            lines[#lines + 1] = '{"type":"event","v":1,"id":"big'
                .. tostring(i)
                .. '","at":'
                .. tostring(i)
                .. ',"loop_id":"big","kind":"k","severity":"info","message":"'
                .. message
                .. '"}'
        end
        write_raw(dir, KEY, table.concat(lines, "\n") .. "\n")
        local r = H.read(KEY)
        assert.are.equal(H.MAX_EVENTS, #r.events.big)
        assert.are.equal("big5000", r.events.big[#r.events.big].id)
        assert.are.equal("big4501", r.events.big[1].id)
    end)

    it("compacts to canonical order, dedupes, shrinks and round-trips the folded result", function()
        assert.is_true(H.record_loop_meta(KEY, { id = "l1", title = "A", created_at = 1 }))
        assert.is_true(H.record_loop_meta(KEY, { id = "l1", title = "B" }))
        assert.is_true(H.record_round_started(KEY, { loop_id = "l1", iteration = 1, started_at = 10, title = "R1" }))
        assert.is_true(H.record_round_settled(KEY, {
            loop_id = "l1",
            iteration = 1,
            status = "completed",
            settled_at = 20,
            headline = "H",
            usage = { a = { b = 1 } },
        }))
        assert.is_true(H.record_round_settled(KEY, {
            loop_id = "l1",
            iteration = 1,
            status = "failed",
            settled_at = 25,
            error = "boom",
        }))
        assert.is_true(H.record_round_started(KEY, { loop_id = "l1", iteration = 2, started_at = 30, title = "R2" }))
        assert.is_true(H.record_event(KEY, { loop_id = "l1", kind = "k", message = "m1", at = 5, id = "ev1" }))
        assert.is_true(H.record_event(KEY, { loop_id = "l1", kind = "k", message = "m2", at = 6, id = "ev2" }))
        assert.is_true(H.record_event(KEY, { loop_id = "l1", kind = "dup", message = "dupe", at = 7, id = "ev1" }))
        assert.is_true(H.record_loop_closed(KEY, {
            loop_id = "l1",
            closed_at = 40,
            close_reason = "max",
            state = "closed",
        }))

        local before = H.read(KEY)
        local before_count = #decode_lines(read_raw(dir, KEY))
        assert.is_true(H.compact(KEY))
        local after = H.read(KEY)
        assert.are.same(before, after)

        local compact_lines = decode_lines(read_raw(dir, KEY))
        assert.is_true(#compact_lines < before_count)
        assert.are.equal("loop_closed", compact_lines[#compact_lines].type)

        local started_count = 0
        local settled_count = 0
        local event_counts = {}
        for _, line in ipairs(compact_lines) do
            assert.are.equal(H.VERSION, line.v)
            if line.type == "round_started" then
                started_count = started_count + 1
            elseif line.type == "round_settled" then
                settled_count = settled_count + 1
            elseif line.type == "event" then
                event_counts[line.id] = (event_counts[line.id] or 0) + 1
            end
        end
        assert.are.equal(2, started_count)
        assert.are.equal(1, settled_count)
        assert.are.equal(1, event_counts.ev1)
        assert.are.equal(1, event_counts.ev2)
    end)

    it("deletes the file when compacting an empty or corrupt ledger", function()
        assert.is_true(H.compact(KEY2))
        assert.is_nil(read_raw(dir, KEY2))

        write_raw(dir, KEY2, "not json\n[]{}\n")
        assert.is_true(H.compact(KEY2))
        assert.is_nil(read_raw(dir, KEY2))
    end)

    it("auto-compacts every 64th append without losing events", function()
        local calls = 0
        local original = H.compact
        H.compact = function(key)
            calls = calls + 1
            return original(key)
        end
        local ok, err = pcall(function()
            for i = 1, 70 do
                assert.is_true(H.record_event(KEY, {
                    loop_id = "auto",
                    kind = "k",
                    message = "m" .. tostring(i),
                    at = i,
                    id = "a" .. tostring(i),
                }))
            end
        end)
        H.compact = original
        if not ok then
            error(err)
        end
        assert.are.equal(1, calls)
        local r = H.read(KEY)
        assert.are.equal(70, #r.events.auto)
        assert.are.equal("a1", r.events.auto[1].id)
        assert.are.equal("a70", r.events.auto[#r.events.auto].id)
    end)

    it("deletes files and cleans up keys, treating missing files as success", function()
        assert.is_true(H.record_event(KEY, { loop_id = "l", kind = "k", message = "m" }))
        assert.is_true(H.record_event(KEY2, { loop_id = "l", kind = "k", message = "m" }))

        assert.is_true(H.delete(KEY))
        assert.is_nil(read_raw(dir, KEY))
        assert.is_true(H.delete(KEY))
        assert.is_true(H.cleanup(KEY2))
        assert.is_nil(read_raw(dir, KEY2))

        assert.is_true(H.record_event(KEY, { loop_id = "l", kind = "k", message = "m" }))
        assert.is_true(H.record_event(KEY2, { loop_id = "l", kind = "k", message = "m" }))
        assert.is_true(H.cleanup({ KEY, KEY2 }))
        assert.is_nil(read_raw(dir, KEY))
        assert.is_nil(read_raw(dir, KEY2))
        assert.is_true(H.cleanup({}))
        assert.is_false(H.cleanup({ 42 }))
    end)

    it("returns false without throwing for invalid inputs", function()
        assert.is_false(H.record_loop_meta("", { id = "l" }))
        assert.is_false(H.record_loop_meta(KEY, {}))
        assert.is_false(H.record_loop_meta(KEY, nil))
        assert.is_false(H.record_round_started(KEY, { loop_id = "", iteration = 1 }))
        assert.is_false(H.record_round_started(KEY, { loop_id = "l", iteration = 0 }))
        assert.is_false(H.record_round_started(KEY, { loop_id = "l", iteration = 1.5 }))
        assert.is_false(H.record_round_settled(KEY, { loop_id = "l", iteration = 1, status = "running" }))
        assert.is_false(H.record_round_settled(KEY, { loop_id = "l", iteration = 1, status = "weird" }))
        assert.is_false(H.record_event(KEY, { loop_id = "", kind = "k" }))
        assert.is_false(H.record_event(KEY, { loop_id = "l", kind = "" }))
        assert.is_false(H.record_event(KEY, nil))
        assert.is_false(H.record_loop_closed(KEY, {}))
        assert.is_false(H.record_backfilled_round(KEY, { loop_id = "l", iteration = 0 }))
        assert.is_false(H.compact("bad key"))
        assert.is_false(H.delete("bad key"))
        assert.is_false(H.cleanup(42))
        assert.is_nil(H.key_for_session({}))
    end)

    it("lazily resolves the history key through pi.loop_store", function()
        local calls = {}
        package.loaded["pi.loop_store"] = {
            key_for_session = function(session)
                calls[#calls + 1] = session
                return session and session.key or nil
            end,
        }
        local session = { key = "abcdef0123456789" }
        assert.are.equal("abcdef0123456789", H.key_for_session(session))
        assert.are.equal(1, #calls)
        assert.are.same(session, calls[1])
        assert.is_nil(H.key_for_session({}))

        package.loaded["pi.loop_store"] = {
            key_for_session = function()
                error("boom")
            end,
        }
        assert.is_nil(H.key_for_session({}))

        package.loaded["pi.loop_store"] = {
            key_for_session = function()
                return 123
            end,
        }
        assert.is_nil(H.key_for_session({}))
    end)
end)
