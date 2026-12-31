-- Loop cards in the chat history: the pure `pi.ui.loop_card` projection
-- and the History/Chat wiring (first event creates the card, later events
-- update it in place, no view falls back to the plain event line).
-- Hermetic: headless buffers and pure view tables only; no real pi process,
-- no user data.

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Chat = require("pi.ui.chat")
local View = require("pi.loop_view")
local LoopCard = require("pi.ui.loop_card")

local TAB = 2823

local function pump(ms)
    vim.wait(ms or 80)
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function text_of(h)
    return table.concat(lines_of(h), "\n")
end

local function row_with(h, needle)
    for i, line in ipairs(lines_of(h)) do
        if line:find(needle, 1, true) then
            return i - 1
        end
    end
    return nil
end

local function count_of(h, needle)
    local n = 0
    for _, line in ipairs(lines_of(h)) do
        if line:find(needle, 1, true) then
            n = n + 1
        end
    end
    return n
end

---@param h pi.ChatHistory
---@param row integer
---@return table[] extmark details at `row`
local function marks_at(h, row)
    local out = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), { row, 0 }, { row, -1 }, { details = true })) do
        out[#out + 1] = mark[4] or {}
    end
    return out
end

---@param h pi.ChatHistory
---@param row integer
---@param hl string
---@return boolean
local function row_has_hl(h, row, hl)
    for _, d in ipairs(marks_at(h, row)) do
        if d.hl_group == hl then
            return true
        end
    end
    return false
end

local function wall_ms()
    local uv = vim.uv or vim.loop
    local sec, usec = uv.gettimeofday()
    return math.floor(sec * 1000 + usec / 1000)
end

---@param overrides table?
---@return table live loop snapshot
local function running_loop(overrides)
    local snap = {
        id = "card1",
        title = "Deploy checks",
        prompt = "run the deploy checks",
        context = "fresh",
        state = "running",
        iterations = 1,
        max_iterations = 2,
        round_status = "running",
        last_started_at = wall_ms() - 60000,
        consecutive_failures = 0,
    }
    for k, v in pairs(overrides or {}) do
        snap[k] = v
    end
    return snap
end

describe("loop card projection", function()
    it("renders a running header with dot, title and dim meta", function()
        local rows = LoopCard.render(
            View.build({
                live = true,
                loop = running_loop(),
                rounds = {},
            }, { now = wall_ms() }),
            { now = wall_ms() }
        )
        assert.is_true(#rows >= 1)
        local header = rows[1]
        assert.are.equal("● Deploy checks · running 1m · R1/2", header.text)
        assert.is_truthy(header.spans[1])
        assert.are.equal(0, header.spans[1][1])
        assert.are.equal("●", header.text:sub(header.spans[1][1] + 1, header.spans[1][2]))
        assert.are.equal("PiLoopCardTitle", header.spans[1][3])
        local groups = {}
        for _, span in ipairs(header.spans) do
            groups[span[3]] = true
        end
        assert.is_true(groups.PiLoopCardMeta)
    end)

    it("renders one row per round with outcome, duration and detail", function()
        local now = wall_ms()
        local rows = LoopCard.render(
            View.build({
                live = true,
                loop = running_loop({
                    state = "waiting",
                    round_status = nil,
                    iterations = 3,
                    next_due_at = now + 300000,
                }),
                rounds = {
                    { loop_id = "card1", iteration = 3, status = "failed", error = "boom", duration_ms = 4000 },
                    { loop_id = "card1", iteration = 2, status = "aborted", duration_ms = 5000 },
                    {
                        loop_id = "card1",
                        iteration = 1,
                        status = "completed",
                        duration_ms = 3000,
                        headline = "did the thing",
                    },
                },
            }, { now = now }),
            { now = now, expanded = true, max_rounds = 10 }
        )
        assert.are.equal("○ Deploy checks · waiting · next in 5m · R3/2", rows[1].text)
        -- expanded: the R3 result round is already in the round list below, so
        -- the standalone (unnumbered) result row is not repeated.
        assert.are.equal("  ✗ R3 failed after 4s boom", rows[2].text)
        assert.are.equal("  ⚠ R2 aborted after 5s", rows[3].text)
        assert.are.equal("  ✓ R1 finished in 3s — did the thing", rows[4].text)
        assert.are.equal("  ▾ <CR> collapse", rows[5].text)
        assert.are.equal(5, #rows, "expanded card repeats no standalone result row")
        local texts = {}
        for _, r in ipairs(rows) do
            texts[#texts + 1] = r.text
        end
        assert.is_nil(
            table.concat(texts, "\n"):find("  ✗ failed after 4s boom", 1, true),
            "no unnumbered duplicate result row"
        )
        -- fixed card highlight groups; errors stay distinct from completed rounds
        assert.are.equal("PiLoopCardError", rows[2].spans[1][3])
        local failed_row = rows[2]
        assert.are.equal("PiLoopCardError", failed_row.spans[1][3])
        local last = failed_row.spans[#failed_row.spans]
        assert.are.equal("PiLoopCardError", last[3])
        assert.is_truthy(failed_row.text:sub(last[1] + 1, last[2]):find("boom", 1, true))
    end)

    it("omits the duplicate running result row while the active round is running", function()
        local now = wall_ms()
        local rows = LoopCard.render(
            View.build({
                live = true,
                loop = running_loop(),
                rounds = {
                    { loop_id = "card1", iteration = 1, status = "running", started_at = now - 60000 },
                },
            }, { now = now }),
            { now = now }
        )
        assert.are.equal("● Deploy checks · running 1m · R1/2", rows[1].text)
        local joined = table.concat(
            vim.tbl_map(function(r)
                return r.text
            end, rows),
            "\n"
        )
        assert.is_nil(joined:find("↻ running", 1, true), "header already shows running; no duplicate result row")
        -- collapsed running card is header + footer only
        assert.are.equal(2, #rows, rows[1].text .. " / " .. (rows[2] and rows[2].text or "<none>"))
    end)

    it("keeps a non-active running result row via latest_round when not active (header shows waiting)", function()
        local now = wall_ms()
        local view = View.build({
            live = true,
            loop = running_loop({ state = "waiting", round_status = nil, next_due_at = now + 300000 }),
            rounds = {
                { loop_id = "card1", iteration = 1, status = "completed", duration_ms = 1000 },
            },
        }, { now = now })
        -- A non-active view whose latest round is running (e.g. ledger round
        -- outlives the snapshot): the header shows waiting, not running, so
        -- the standalone running result row must be kept.
        view.is_active = false
        view.current_round = nil
        view.latest_round = { loop_id = "card1", iteration = 1, status = "running", started_at = now - 30000 }
        local rows = LoopCard.render(view, { now = now })
        assert.are.equal("○ Deploy checks · waiting · next in 5m · R1/2", rows[1].text)
        local joined = table.concat(
            vim.tbl_map(function(r)
                return r.text
            end, rows),
            "\n"
        )
        assert.is_truthy(joined:find("↻ running", 1, true), "waiting header does not duplicate the running row")
    end)

    it("keeps the result row when collapsed (completed round)", function()
        local now = wall_ms()
        local rows = LoopCard.render(
            View.build({
                live = true,
                loop = running_loop({ state = "waiting", round_status = nil, next_due_at = now + 300000 }),
                rounds = {
                    {
                        loop_id = "card1",
                        iteration = 1,
                        status = "completed",
                        duration_ms = 3000,
                        headline = "all good",
                    },
                },
            }, { now = now }),
            { now = now }
        )
        assert.are.equal("  ✓ finished in 3s — all good", rows[2].text, "collapsed completed result row retained")
    end)

    it("keeps the result row when max_rounds truncates the result round out of the expanded list", function()
        -- The result round is rounds[3] (R1 completed) but max_rounds=1 only
        -- renders R3; however latest_round is rounds[1], so to make the
        -- not-visible path reachable we point latest_round at R1 directly.
        local now = wall_ms()
        local view = View.build({
            live = true,
            loop = running_loop({ state = "waiting", round_status = nil, iterations = 3, next_due_at = now + 300000 }),
            rounds = {
                { loop_id = "card1", iteration = 3, status = "completed", duration_ms = 3000, headline = "latest" },
                { loop_id = "card1", iteration = 2, status = "completed", duration_ms = 2000 },
                { loop_id = "card1", iteration = 1, status = "completed", duration_ms = 1000, headline = "earliest" },
            },
        }, { now = now })
        view.latest_round = view.rounds[3]
        view.current_round = nil
        local rows = LoopCard.render(view, { now = now, expanded = true, max_rounds = 1 })
        local joined = table.concat(
            vim.tbl_map(function(r)
                return r.text
            end, rows),
            "\n"
        )
        assert.is_truthy(
            joined:find("finished in 1s — earliest", 1, true),
            "standalone result row kept when result round is truncated out"
        )
        assert.is_nil(joined:find("R1 finished", 1, true), "R1 round row itself is truncated out")
    end)

    it("does not repeat a visible result round standalone when expanded (max_rounds window)", function()
        local now = wall_ms()
        local rows = LoopCard.render(
            View.build({
                live = true,
                loop = running_loop({
                    state = "waiting",
                    round_status = nil,
                    iterations = 3,
                    next_due_at = now + 300000,
                }),
                rounds = {
                    { loop_id = "card1", iteration = 3, status = "completed", duration_ms = 3000, headline = "latest" },
                    { loop_id = "card1", iteration = 2, status = "completed", duration_ms = 2000 },
                    { loop_id = "card1", iteration = 1, status = "completed", duration_ms = 1000 },
                },
            }, { now = now }),
            { now = now, expanded = true, max_rounds = 1 }
        )
        -- max_rounds=1 shows R3 as a round row; the standalone result must not duplicate a visible round.
        -- To exercise the not-visible path use max_rounds window that excludes latest: latest is current_round,
        -- so with max_rounds=1 it IS visible. Instead assert no unnumbered duplicate here.
        local joined = table.concat(
            vim.tbl_map(function(r)
                return r.text
            end, rows),
            "\n"
        )
        assert.is_nil(
            joined:find("  ✓ finished in 3s — latest", 1, true),
            "visible result round is not repeated standalone"
        )
        assert.is_truthy(joined:find("R3 finished", 1, true), "round row for the result round is present")
    end)

    it("renders closed loops with their close reason and hidden-round note", function()
        local rows = LoopCard.render(
            View.build({
                live = false,
                meta = { id = "card1", title = "Deploy checks", close_reason = "max_iterations", closed_at = 90 },
                rounds = {
                    { loop_id = "card1", iteration = 1, status = "completed", duration_ms = 1000 },
                },
                truncated = { bytes = false, rounds = true, events = false, rounds_dropped = 4 },
            }),
            { now = 100, max_rounds = 1 }
        )
        assert.are.equal("■ Deploy checks · closed · max iterations · R1", rows[1].text)
        assert.are.equal("PiLoopCardMuted", rows[1].spans[1][3])
        assert.are.equal("  ✓ finished in 1s", rows[2].text)
        assert.are.equal("  ▸ 1 round · <CR> expand · ledger truncated", rows[3].text)
        assert.are.equal("PiLoopCardMuted", rows[3].spans[1][3])
    end)

    it("hard-wraps long round detail within the width with aligned continuation rows", function()
        local detail = string.rep("headline words ", 20)
        local width = 40
        local rows = LoopCard.render(
            View.build({
                live = false,
                meta = { id = "card1", title = "T", created_at = 1 },
                rounds = {
                    { loop_id = "card1", iteration = 1, status = "completed", duration_ms = 1000, headline = detail },
                },
            }),
            { now = 10, width = width }
        )
        assert.is_true(#rows >= 2, "long detail should wrap to multiple rows")
        for i, row in ipairs(rows) do
            assert.is_true(vim.fn.strdisplaywidth(row.text) <= width, "row " .. i .. " exceeds width: " .. row.text)
            for _, span in ipairs(row.spans) do
                assert.is_true(span[2] <= #row.text, "span exceeds row " .. i)
                assert.is_true(span[1] < span[2], "empty span on row " .. i)
            end
        end
        for i = 3, #rows do
            assert.are.equal("  ", rows[i].text:sub(1, 2), "continuation rows stay indented")
        end
    end)
end)

describe("loop card history wiring", function()
    local saved_render, saved_align, saved_assistant_render
    local h

    before_each(function()
        saved_render = Config.options.render
        saved_align = Config.options.user_message_align
        saved_assistant_render = Config.options.assistant_render
        Config.options.render = { engine = "builtin" }
        Config.options.user_message_align = "left"
        Config.options.assistant_render = "grouped"
        require("pi.ui.render")._reset()
        require("pi.ui.highlights").setup()
        h = History.new(TAB)
    end)

    after_each(function()
        if h and h:buf() and vim.api.nvim_buf_is_valid(h:buf()) then
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end
        h = nil
        Config.options.render = saved_render
        Config.options.user_message_align = saved_align
        Config.options.assistant_render = saved_assistant_render
        require("pi.ui.render")._reset()
        isolate_env.check(iso)
    end)

    it("creates the card on the first event and updates it in place on later ones", function()
        local now = wall_ms()
        local v1 = View.build({
            live = true,
            loop = running_loop(),
            rounds = {
                { loop_id = "card1", iteration = 1, status = "running", started_at = now - 60000 },
            },
        }, { now = now })
        h:add_loop_event({
            at = 1,
            loop_id = "card1",
            kind = "round_started",
            severity = "info",
            message = "Deploy checks · Round #1 started",
        }, { view = v1 })
        pump()
        local card_row = row_with(h, "Deploy checks · running 1m · R1/2")
        assert.is_not_nil(card_row)
        assert.is_true(row_has_hl(h, card_row, "PiLoopCardTitle"))
        assert.is_nil(text_of(h):find("Round #1 started", 1, true), "event text is not rendered on the card path")

        -- round settles: the same card is rebuilt from the new view, in place
        local v2 = View.build({
            live = true,
            loop = running_loop({ state = "waiting", round_status = nil, next_due_at = now + 330000 }),
            rounds = {
                { loop_id = "card1", iteration = 1, status = "completed", duration_ms = 3000, headline = "all good" },
            },
        }, { now = now })
        local before = #lines_of(h)
        h:add_loop_event({
            at = 2,
            loop_id = "card1",
            kind = "round_finished",
            severity = "ok",
            message = "Deploy checks · Round #1 finished in 3s — all good",
        }, { view = v2 })
        pump()
        assert.are.equal(1, count_of(h, "Deploy checks"), "card must update in place, not append")
        assert.is_not_nil(row_with(h, "waiting · next in 5m · R1/2"))
        local round_row = row_with(h, "finished in 3s — all good")
        assert.is_not_nil(round_row)
        assert.is_true(row_has_hl(h, round_row, "PiLoopCardResult"))
        assert.is_nil(text_of(h):find("running 1m", 1, true), "stale running state must be replaced")
        -- the running v1 card is header+footer (no duplicate running row); the
        -- settled v2 card gains the completed result row in place.
        assert.are.equal(before + 1, #lines_of(h), "settled card adds its completed result row in place")

        -- identical content is a no-op (same signature, marks untouched)
        local card = h._loop_cards.card1
        assert.is_not_nil(card)
        local marks_before = { unpack(card.marks) }
        h:add_loop_event({
            at = 3,
            loop_id = "card1",
            kind = "resumed",
            severity = "info",
            message = "Deploy checks resumed",
        }, { view = v2 })
        pump()
        assert.are.same(marks_before, h._loop_cards.card1.marks)
    end)

    it("keeps conversation content around an updated card", function()
        local now = wall_ms()
        local v1 = View.build({ live = true, loop = running_loop(), rounds = {} }, { now = now })
        h:add_loop_event({
            at = 1,
            loop_id = "card1",
            kind = "round_started",
            severity = "info",
            message = "first event",
        }, { view = v1 })
        pump()
        h:add_user_message("user question")
        pump()
        local user_row = row_with(h, "user question")
        assert.is_not_nil(user_row)
        local card_row = row_with(h, "running 1m")
        assert.is_not_nil(card_row)
        assert.is_true(user_row > card_row)

        local v2 = View.build({
            live = true,
            loop = running_loop({ state = "waiting", round_status = nil, next_due_at = now + 150000 }),
            rounds = {
                { loop_id = "card1", iteration = 1, status = "aborted", duration_ms = 2000, error = "cancelled" },
            },
        }, { now = now })
        h:add_loop_event({
            at = 2,
            loop_id = "card1",
            kind = "round_aborted",
            severity = "warn",
            message = "second event",
        }, { view = v2 })
        pump()
        assert.are_not_nil(row_with(h, "user question"), "later content survives the card update")
        assert.is_not_nil(row_with(h, "aborted after 2s — cancelled"))
        assert.are.equal(1, count_of(h, "Deploy checks"))
    end)

    it("renders separate cards per loop and rebuilds after clear", function()
        local now = wall_ms()
        h:add_loop_event({
            at = 1,
            loop_id = "aaa1",
            kind = "started",
            severity = "info",
            message = "loop one started",
        }, {
            view = View.build({ live = true, loop = running_loop({ id = "aaa1", title = "Alpha" }) }, { now = now }),
        })
        h:add_loop_event({
            at = 2,
            loop_id = "bbb2",
            kind = "started",
            severity = "info",
            message = "loop two started",
        }, {
            view = View.build({
                live = true,
                loop = running_loop({ id = "bbb2", title = "Beta", state = "waiting", next_due_at = now + 150000 }),
                rounds = {},
            }, { now = now }),
        })
        pump()
        assert.are.equal(1, count_of(h, "Alpha"))
        assert.are.equal(1, count_of(h, "Beta"))
        assert.are_not_nil(row_with(h, "Beta · waiting · next in 2m · R1/2"))

        h:clear()
        assert.is_nil(next(h._loop_cards or {}), "clear drops card anchors")
        h:add_loop_event({
            at = 3,
            loop_id = "aaa1",
            kind = "round_started",
            severity = "info",
            message = "alpha round one started",
        }, {
            view = View.build({ live = true, loop = running_loop({ id = "aaa1", title = "Alpha" }) }, { now = now }),
        })
        pump()
        assert.are.equal(1, count_of(h, "Alpha"))
    end)

    it("falls back to the plain event line without a view", function()
        h:add_loop_event({ at = 1, loop_id = "card1", kind = "started", severity = "info", message = "plain fallback" })
        pump()
        assert.is_not_nil(row_with(h, "↻ plain fallback"))
        h:add_loop_event({
            at = 2,
            loop_id = "",
            kind = "started",
            severity = "info",
            message = "no loop id with view",
        }, { view = View.build({ live = true, loop = running_loop() }, { now = wall_ms() }) })
        pump()
        assert.is_not_nil(row_with(h, "↻ no loop id with view"))
    end)

    it("Chat resolves no session to a nil view and renders the plain line", function()
        local chat = Chat.new(TAB + 1, "side", {
            send = function()
                return true
            end,
        })
        local ok, err = pcall(function()
            assert.is_nil(chat:_loop_view_for({ loop_id = "card1" }))
            chat:add_loop_event({
                at = 1,
                loop_id = "card1",
                kind = "started",
                severity = "info",
                message = "chat fallback",
            })
            pump()
            assert.is_not_nil(row_with(chat._history, "↻ chat fallback"))
        end)
        pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
        assert.is_true(ok, tostring(err))
    end)

    it("re-locates a card whose anchor drifted above it (cursor lookup and toggle)", function()
        local now = wall_ms()
        local v1 = View.build({
            live = true,
            loop = running_loop(),
            rounds = {
                { loop_id = "card1", iteration = 1, status = "completed", duration_ms = 1200, headline = "done" },
            },
        }, { now = now })
        h:add_loop_event(
            { at = 1, loop_id = "card1", kind = "started", severity = "info", message = "x" },
            { view = v1 }
        )
        pump()
        local card = h._loop_cards.card1
        assert.is_not_nil(card)
        local start = h:_loop_card_start(card)
        assert.is_not_nil(start)
        assert.are.equal("card1", h:loop_card_loop_id_at(start))

        -- Simulate the startup-block removal path: the card is pushed down by
        -- content inserted above it while its extmark keeps the old row.
        h:_with_modifiable(function()
            vim.api.nvim_buf_set_lines(h:buf(), 0, 0, false, { "preamble one", "preamble two" })
        end)
        assert.are.equal("card1", h:loop_card_loop_id_at(start + 2), "the card is found at its real row")
        assert.is_nil(h:loop_card_loop_id_at(start), "the stale anchor row no longer claims the card")

        local ok, expanded = h:toggle_loop_card("card1", v1)
        assert.is_true(ok)
        assert.is_true(expanded)
        pump()
        assert.is_not_nil(row_with(h, "R1 finished in 1s"), "toggling rewrites the same card in place")
        assert.are.equal(1, count_of(h, "Deploy checks"), "the drifted anchor never appends a duplicate card")
    end)
end)
