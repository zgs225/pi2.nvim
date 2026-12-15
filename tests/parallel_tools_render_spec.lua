-- Parallel tool calls — render core (L1 overlap fixtures).
--
-- pi executes N tool calls of one assistant message concurrently: every
-- `tool_execution_start` arrives in source order, `tool_execution_update`
-- interleaves per `toolCallId`, and `tool_execution_end` arrives in completion
-- order (DESIGN.md §3). These fixtures drive synthetic overlapping events
-- straight through the History API (no backend, no timers other than the
-- History's own) and pin the rendering contract:
--
--   I2  row order = emission order; completion order never reorders rows.
--   I3  every block is self-contained: its live rows, output and footer land
--       inside its own [header, footer] row range and never inside a
--       neighbour's rows.
--
-- A block is addressed through the unique body text of its input (`bash`
-- renders the command as its first body row) and located by its fold-marked
-- header, so no fixture depends on nerd-font icons or on the agent label row
-- (which carries a timestamp).

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local FOLD = Tools.GLYPHS.FOLD_OPEN

--- Flush the event loop: scheduled callbacks plus the stream-flush timer.
---@param ms integer?
local function pump(ms)
    vim.wait(ms or 60)
end

---@param buf integer
---@return string[]
local function lines_of(buf)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

--- Rows (0-indexed) of every buffer line containing `sub` (plain match).
---@param buf integer
---@param sub string
---@return integer[]
local function rows_with(buf, sub)
    local out = {}
    for i, line in ipairs(lines_of(buf)) do
        if line:find(sub, 1, true) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

---@param buf integer
---@param sub string
---@return integer
local function row_of(buf, sub)
    local rows = rows_with(buf, sub)
    assert.are.equal(
        1,
        #rows,
        ("expected exactly one row containing %q, got %d:\n%s"):format(sub, #rows, table.concat(lines_of(buf), "\n"))
    )
    return rows[1]
end

--- Row of the header that owns the block whose first body row contains `body_text`:
--- the nearest fold-marked row above it.
---@param buf integer
---@param body_text string
---@return integer
local function header_row(buf, body_text)
    for row = row_of(buf, body_text) - 1, 0, -1 do
        local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
        if line:sub(1, #FOLD) == FOLD then
            return row
        end
    end
    error(("no tool header above %q"):format(body_text))
end

--- Wait for `pred`, then flush once more so the assertion sees the settled
--- buffer. Budget is 10 s because `make test` runs 8 headless children.
---@param pred fun(): boolean
---@param what string
local function wait_for(pred, what)
    assert.is_true(vim.wait(10000, pred, 5), "timed out waiting for " .. what)
    pump(60)
end

--- A `tool_execution_update` message carrying the tool's latest full text.
---@param text string
---@return table
local function live(text)
    return { partialResult = { content = { { type = "text", text = text } } } }
end

--- A tool result carrying `text` as its output.
---@param text string
---@return table
local function result(text)
    return { content = { { type = "text", text = text } } }
end

describe("parallel tool calls: render core", function()
    local saved_flush_ms
    local created

    before_each(function()
        created = {}
        saved_flush_ms = History._stream_flush_ms
        History._stream_flush_ms = 1
        Config.options.render = { engine = "builtin" }
        -- These fixtures pin the flat per-block geometry (header/body/output/
        -- footer) of concurrent tool calls; grouped runs wrap blocks in a
        -- summary row and are covered by their own specs.
        Config.options.assistant_render = "classic"
        require("pi.ui.render")._reset()
    end)

    after_each(function()
        for _, h in ipairs(created) do
            pcall(function()
                h:clear()
            end)
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end
        History._stream_flush_ms = saved_flush_ms
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        require("pi.ui.render")._reset()
    end)

    ---@param tab integer
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        -- Never auto-collapse: the fixtures assert on rendered rows.
        h._blocks_expanded = true
        created[#created + 1] = h
        return h
    end

    it("keeps emission order when a later tool finishes first (A above B)", function()
        local h = new_history(1701)
        local buf = h:buf()

        h:on_agent_start(nil)
        pump(40)
        h:on_tool_start("bash", "a", { command = "cmd-a" })
        h:on_tool_start("bash", "b", { command = "cmd-b" })
        wait_for(function()
            return #rows_with(buf, "cmd-b") == 1
        end, "both tool blocks")

        -- Interleaved live output: one region per block, each inside its block.
        h:on_tool_update("bash", "a", live("live-a"))
        wait_for(function()
            return #rows_with(buf, "live-a") == 1
        end, "A's live row")
        h:on_tool_update("bash", "b", live("live-b"))
        wait_for(function()
            return #rows_with(buf, "live-b") == 1
        end, "B's live row")

        assert.is_true(row_of(buf, "cmd-a") < row_of(buf, "cmd-b"), "headers follow emission order")
        assert.is_true(
            row_of(buf, "live-a") < header_row(buf, "cmd-b"),
            "A's live rows stay above B's header (inside A's block)"
        )
        assert.is_true(row_of(buf, "live-b") > header_row(buf, "cmd-b"), "B's live rows belong to B's block")

        -- Completion order is the reverse of emission order.
        h:on_tool_end("bash", "b", result("res-b"), false)
        wait_for(function()
            return #rows_with(buf, "res-b") == 1
        end, "B's output")
        assert.are.equal(0, #rows_with(buf, "live-b"), "B's live region is released on B's end")
        assert.are.equal(1, #rows_with(buf, "live-a"), "A's live region survives B's end")
        assert.is_true(row_of(buf, "res-b") > header_row(buf, "cmd-b"), "B's output sits below B's header")

        h:on_tool_end("bash", "a", result("res-a"), false)
        wait_for(function()
            return #rows_with(buf, "res-a") == 1
        end, "A's output")

        local a_hdr = header_row(buf, "cmd-a")
        local b_hdr = header_row(buf, "cmd-b")
        assert.is_true(a_hdr < b_hdr, "headers keep emission order after reversed completion")
        assert.is_true(row_of(buf, "res-a") > a_hdr, "A's output is below A's header")
        assert.is_true(row_of(buf, "res-a") < b_hdr, "A's output stays above B's header (own block only)")
        assert.is_true(row_of(buf, "res-b") > b_hdr, "B's output is below B's header")
        assert.are.equal(0, #rows_with(buf, "live-a"), "no live rows left behind on A")
        for _, sub in ipairs({ "cmd-b", "res-b" }) do
            assert.is_true(row_of(buf, sub) > b_hdr, ("B's %q row may not sit inside A's block"):format(sub))
        end
    end)

    it("keeps each block's rows intact when the earlier tool's live region shrinks", function()
        local h = new_history(1702)
        local buf = h:buf()

        h:on_tool_start("bash", "a", { command = "cmd-a" })
        h:on_tool_start("bash", "b", { command = "cmd-b" })
        wait_for(function()
            return #rows_with(buf, "cmd-b") == 1
        end, "both tool blocks")

        h:on_tool_update("bash", "a", live("live-a-one\nlive-a-two\nlive-a-three"))
        h:on_tool_update("bash", "b", live("live-b-one\nlive-b-two"))
        wait_for(function()
            return #rows_with(buf, "live-b-two") == 1 and #rows_with(buf, "live-a-three") == 1
        end, "both live regions")

        local b_hdr = header_row(buf, "cmd-b")
        assert.is_true(row_of(buf, "live-a-three") < b_hdr, "A's live rows are above B's header")
        assert.are.equal(row_of(buf, "live-b-one") + 1, row_of(buf, "live-b-two"), "B's live rows are adjacent")
        assert.is_true(row_of(buf, "live-b-one") > b_hdr, "B's live rows are below B's header")

        -- A's live region shrinks from three rows to one.
        h:on_tool_update("bash", "a", live("live-a-shrunk"))
        wait_for(function()
            return #rows_with(buf, "live-a-shrunk") == 1
        end, "A's shrunk live region")
        pump(60)
        assert.are.equal(0, #rows_with(buf, "live-a-two"), "A's superseded live row is gone")
        assert.are.equal(0, #rows_with(buf, "live-a-three"), "A's superseded live row is gone")
        local b_hdr2 = header_row(buf, "cmd-b")
        assert.is_true(row_of(buf, "live-a-shrunk") < b_hdr2, "A's shrunk region stays above B's header")
        assert.are.equal(
            row_of(buf, "live-b-one") + 1,
            row_of(buf, "live-b-two"),
            "B's live rows stay adjacent after A's shrink"
        )
        assert.is_true(row_of(buf, "live-b-one") > b_hdr2, "B's live rows are not swallowed by A's shrink")
        assert.are.equal(
            "live-b-two",
            lines_of(buf)[row_of(buf, "live-b-two") + 1],
            "B's live row content is untouched by A's live-region replace"
        )

        -- Reversed completion: B ends while A still runs.
        h:on_tool_end("bash", "b", result("res-b-one\nres-b-two"), false)
        wait_for(function()
            return #rows_with(buf, "res-b-two") == 1
        end, "B's multi-line output")
        assert.are.equal(0, #rows_with(buf, "live-b-one"), "B's live rows are released on B's end")
        assert.are.equal(1, #rows_with(buf, "live-a-shrunk"), "A's live row survives B's end")
        local b_hdr3 = header_row(buf, "cmd-b")
        assert.are.equal(
            row_of(buf, "res-b-one") + 1,
            row_of(buf, "res-b-two"),
            "B's output rows stay adjacent inside B's block"
        )
        assert.is_true(row_of(buf, "res-b-one") > b_hdr3, "B's output sits below B's header")

        h:on_tool_end("bash", "a", result("res-a"), false)
        wait_for(function()
            return #rows_with(buf, "res-a") == 1
        end, "A's output")
        local a_hdr = header_row(buf, "cmd-a")
        local b_hdr4 = header_row(buf, "cmd-b")
        assert.is_true(a_hdr < b_hdr4, "A's block stays above B's block")
        assert.is_true(row_of(buf, "res-a") < b_hdr4, "A's output never lands inside B's block")
        assert.are.equal(
            row_of(buf, "res-b-one") + 1,
            row_of(buf, "res-b-two"),
            "B's output rows are untouched by A's end"
        )
        assert.are.equal(0, #rows_with(buf, "live-a-shrunk"), "no live rows left behind on A")
    end)

    it("bounds A's live-region replace by its anchored rows, not a stale line count", function()
        local h = new_history(1708)
        local buf = h:buf()

        h:on_tool_start("bash", "a", { command = "cmd-a" })
        h:on_tool_start("bash", "b", { command = "cmd-b" })
        wait_for(function()
            return #rows_with(buf, "cmd-b") == 1
        end, "both tool blocks")

        h:on_tool_update("bash", "a", live("live-a-one\nlive-a-two\nlive-a-three"))
        h:on_tool_update("bash", "b", live("live-b-one\nlive-b-two"))
        wait_for(function()
            return #rows_with(buf, "live-b-two") == 1 and #rows_with(buf, "live-a-three") == 1
        end, "both live regions")

        -- Invariant I3: only rows inside A's own live range may be deleted or
        -- replaced; rows outside it are untouched. Put a neighbour row just
        -- past A's exclusive live-region end, then remove one row from inside
        -- A's live range (a structural row-count change the next update does
        -- not know about). An anchored region tracks both edits: its end moves
        -- left with the internal removal and stays before the boundary row. A
        -- stale stored line count still spans the original row count and eats
        -- the neighbour row on the next replace.
        h:_with_modifiable(function()
            local boundary = row_of(buf, "live-a-three") + 1
            vim.api.nvim_buf_set_lines(buf, boundary, boundary, false, { "neighbour-boundary-row" })
            local inside = row_of(buf, "live-a-two")
            vim.api.nvim_buf_set_lines(buf, inside, inside + 1, false, {})
        end)

        h:on_tool_update("bash", "a", live("live-a-shrunk"))
        wait_for(function()
            return #rows_with(buf, "live-a-shrunk") == 1
        end, "A's shrunk live region")
        pump(60)

        assert.are.equal(0, #rows_with(buf, "live-a-one"), "A's superseded live row is gone")
        assert.are.equal(0, #rows_with(buf, "live-a-two"), "A's superseded live row is gone")
        assert.are.equal(0, #rows_with(buf, "live-a-three"), "A's superseded live row is gone")
        assert.are.equal(
            1,
            #rows_with(buf, "neighbour-boundary-row"),
            "the neighbour row just past A's live region is not eaten by A's replace"
        )
        local b_hdr = header_row(buf, "cmd-b")
        assert.is_true(row_of(buf, "live-a-shrunk") < b_hdr, "A's shrunk region stays above B's header")
        assert.is_true(row_of(buf, "neighbour-boundary-row") < b_hdr, "the neighbour row stays above B's header")
        assert.are.equal(1, #rows_with(buf, "live-b-one"), "B's first live row survives A's replace")
        assert.are.equal(1, #rows_with(buf, "live-b-two"), "B's second live row survives A's replace")
        assert.are.equal(
            row_of(buf, "live-b-one") + 1,
            row_of(buf, "live-b-two"),
            "B's live rows stay adjacent after A's replace"
        )
        assert.is_true(row_of(buf, "live-b-one") > b_hdr, "B's live rows stay inside B's block")
    end)

    it("synthesizes a block for an end whose toolCallId was never started", function()
        local h = new_history(1703)
        local buf = h:buf()

        h:on_tool_start("bash", "a", { command = "cmd-a" })
        wait_for(function()
            return #rows_with(buf, "cmd-a") == 1
        end, "the known tool block")
        h:on_tool_end("bash", "a", result("res-a"), false)
        wait_for(function()
            return #rows_with(buf, "res-a") == 1
        end, "the known tool's output")
        pump(60)
        local before = lines_of(buf)

        -- An end for an id the UI never saw start (Q3: synthesize a minimal
        -- block; never append the output under the previous tool's block).
        h:on_tool_end("bash", "ghost", result("ghost-res"), false)
        wait_for(function()
            return #rows_with(buf, "ghost-res") == 1
        end, "the unknown tool's output")
        pump(60)

        local after = lines_of(buf)
        for i = 1, #before do
            assert.are.equal(before[i], after[i], ("row %d changed on an unknown toolCallId end"):format(i - 1))
        end
        local headers = rows_with(buf, "bash")
        assert.are.equal(
            2,
            #headers,
            "the unknown tool's end must open its own header row (not write into the previous block)"
        )
        assert.is_true(headers[2] > headers[1], "the synthesized header follows the known block")
        assert.is_true(row_of(buf, "ghost-res") > headers[2], "the unknown tool's output renders below its own header")
    end)

    it("closes every unfinished block on abort in emission order, exactly once", function()
        ---@param tab integer
        ---@return pi.ChatHistory
        local function abort_fixture(tab)
            local h = new_history(tab)
            local buf = h:buf()
            h:on_tool_start("bash", "a", { command = "cmd-a" })
            h:on_tool_start("bash", "b", { command = "cmd-b" })
            wait_for(function()
                return #rows_with(buf, "cmd-b") == 1
            end, "two running blocks")
            h:mark_pending_tools_errored("aborted")
            wait_for(function()
                return #rows_with(buf, Config.options.labels.tool_failure) == 2
            end, "both blocks closed")
            pump(80)
            return h
        end

        local h = abort_fixture(1704)
        local buf = h:buf()
        local a_hdr = header_row(buf, "cmd-a")
        local b_hdr = header_row(buf, "cmd-b")
        local footers = rows_with(buf, Config.options.labels.tool_failure)

        assert.are.equal(2, #footers, "exactly one footer per unfinished block (no duplicate close)")
        assert.are.equal(2, #rows_with(buf, "aborted"), "each block is closed with the abort message exactly once")
        assert.is_true(a_hdr < b_hdr, "abort keeps emission order")
        assert.is_true(footers[1] > a_hdr and footers[1] < b_hdr, "A's footer sits inside A's block, above B's header")
        assert.is_true(footers[2] > b_hdr, "B's footer sits inside B's block")

        -- Determinism: `mark_pending_tools_errored` must not depend on hash order.
        local again = abort_fixture(1714)
        assert.are.same(lines_of(buf), lines_of(again:buf()), "abort rendering is deterministic")
    end)

    it("lands a sealed text batch at its emission row, above the next tool header", function()
        local h = new_history(1705)
        local buf = h:buf()

        h:on_agent_start(nil)
        pump(40)
        -- Seal the open text batch at a structural dispatch and start B in the
        -- same event-loop turn: B's scheduled callback must not drag the text
        -- below B's header.
        h:on_text_delta("sealed-text")
        h:on_tool_start("bash", "b", { command = "cmd-b" })
        wait_for(function()
            return #rows_with(buf, "cmd-b") == 1 and #rows_with(buf, "sealed-text") == 1
        end, "the text batch and B's header")

        assert.is_true(
            row_of(buf, "sealed-text") < header_row(buf, "cmd-b"),
            "text emitted before B stays above B's header"
        )

        h:on_tool_end("bash", "b", result("res-b"), false)
        wait_for(function()
            return #rows_with(buf, "res-b") == 1
        end, "B's output")
        assert.are.equal(1, #rows_with(buf, "sealed-text"), "the text batch is rendered exactly once")
        assert.is_true(
            row_of(buf, "sealed-text") < header_row(buf, "cmd-b"),
            "the text batch keeps its row when B's block grows"
        )
    end)

    it("keeps the running tool's spinner alive after the status text is cleared", function()
        local h = new_history(1706)
        local buf = h:buf()

        --- The animated frame currently painted as the block's spinner.
        ---@param blk table
        ---@return string
        local function spinner_frame(blk)
            if not blk or not blk.spinner_extmark then
                return "<no spinner extmark>"
            end
            local pos = vim.api.nvim_buf_get_extmark_by_id(buf, h:ns(), blk.spinner_extmark, {})
            if not pos[1] then
                return "<spinner extmark lost>"
            end
            local marks = vim.api.nvim_buf_get_extmarks(buf, h:ns(), { pos[1], 0 }, { pos[1], -1 }, { details = true })
            for _, m in ipairs(marks) do
                if m[1] == blk.spinner_extmark then
                    local virt = m[4] and m[4].virt_text
                    return (virt and virt[1] and virt[1][1]) or "<no virt text>"
                end
            end
            return "<spinner extmark not found>"
        end

        h:on_agent_start(nil)
        h:set_status({ type = "agent", text = "Working…" })
        wait_for(function()
            return h._spinner_timer ~= nil
        end, "the busy spinner timer")
        h:on_tool_start("bash", "a", { command = "cmd-a" })
        wait_for(function()
            return h._tool_blocks["a"] ~= nil and h._tool_blocks["a"].spinner_extmark ~= nil
        end, "the tool block's spinner extmark")

        -- A mid-run status reset (compaction / retry) clears the busy text but
        -- leaves the block running: its spinner must keep animating.
        h:set_status(nil)
        pump(100)
        local blk = h._tool_blocks["a"]
        local first = spinner_frame(blk)
        pump(500)
        local second = spinner_frame(blk)
        assert.is_true(
            first ~= second,
            ("the running tool's spinner froze when the status text was cleared (frame %q)"):format(first)
        )
        assert.is_not_nil(h._spinner_timer, "the spinner timer stays armed while a block is unfinished")

        h:on_tool_end("bash", "a", result("res-a"), false)
        wait_for(function()
            return h._tool_blocks["a"] and h._tool_blocks["a"].finished
        end, "the block to finish")
        pump(200)
        assert.is_nil(h._spinner_timer, "the spinner timer stops once no block is unfinished")
    end)

    it("renders a lone (N=1) tool block unchanged: header, body, output, footer", function()
        local h = new_history(1707)
        local buf = h:buf()

        h:on_agent_start(nil)
        pump(40)
        h:on_tool_start("bash", "a", { command = "cmd-a" })
        wait_for(function()
            return #rows_with(buf, "cmd-a") == 1
        end, "the tool body")
        h:on_tool_end("bash", "a", result("res-a"), false)
        wait_for(function()
            return #rows_with(buf, "res-a") == 1
        end, "the tool output")
        pump(80)

        local lines = lines_of(buf)
        local hdr = header_row(buf, "cmd-a")
        assert.is_true(lines[hdr + 1]:find("bash", 1, true) ~= nil, "the header names the tool")
        assert.are.equal(FOLD, lines[hdr + 1]:sub(1, #FOLD), "the header carries the fold glyph")
        assert.are.same(
            { "cmd-a", "", "res-a", "" },
            { lines[hdr + 2], lines[hdr + 3], lines[hdr + 4], lines[hdr + 5] },
            "body, blank, output, blank footer — no extra rows for a single tool"
        )
        assert.are.equal(hdr + 5, #lines, "nothing renders below the lone block's footer")
    end)
end)
