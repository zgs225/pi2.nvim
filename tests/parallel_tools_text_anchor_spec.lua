-- Parallel tool calls — text-batch anchors (DESIGN.md §5.3 item 4 / §7 L1.6).
--
-- A text batch sealed at a structural dispatch must remember the row where it
-- was emitted. Popping it later inserts the text at that anchor, so a batch
-- emitted before a later structural header cannot be dragged below it when
-- multiple sealed batches and structural callbacks interleave. The fixture
-- renders a later tool header ahead of the queued drain and asserts the first
-- sealed batch stays above it (the old buffer-end append placed it below).

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local FOLD = Tools.GLYPHS.FOLD_OPEN

local function pump(ms)
    vim.wait(ms or 60)
end

---@param buf integer
---@return string[]
local function lines_of(buf)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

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

--- Row of the fold-marked header above the block whose body has `body_text`.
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

---@param pred fun(): boolean
---@param what string
local function wait_for(pred, what)
    assert.is_true(vim.wait(10000, pred, 5), "timed out waiting for " .. what)
    pump(60)
end

describe("parallel tool calls: text batch anchors", function()
    local saved_flush_ms
    local created

    before_each(function()
        created = {}
        saved_flush_ms = History._stream_flush_ms
        History._stream_flush_ms = 1
        Config.options.render = { engine = "builtin" }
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
        require("pi.ui.render")._reset()
    end)

    ---@param tab integer
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        h._blocks_expanded = true
        created[#created + 1] = h
        return h
    end

    it("keeps sealed text batches above a later tool header when callbacks interleave", function()
        local h = new_history(1721)
        local buf = h:buf()

        h:on_agent_start(nil)
        pump(40)

        -- Seal two text batches on structural dispatches, leaving their
        -- callbacks queued, then start a tool in the same event-loop turn.
        h:on_text_delta("batch-one")
        h:on_tool_start("bash", "a", { command = "cmd-a" })
        h:on_text_delta("batch-two")
        h:on_tool_start("bash", "b", { command = "cmd-b" })

        -- A later tool header lands at the emission boundary before the queued
        -- batch callbacks drain (the row-level shape a structural pass writes).
        -- The old end-append pop writes the sealed batches underneath it.
        local icon = Tools.get_tool_icon("bash")
        local at = vim.api.nvim_buf_line_count(buf)
        h:_with_modifiable(function()
            vim.api.nvim_buf_set_lines(buf, at, at, false, { FOLD .. icon .. " bash  late", "  cmd-late" })
        end)

        wait_for(function()
            return #rows_with(buf, "batch-one") == 1
                and #rows_with(buf, "batch-two") == 1
                and #rows_with(buf, "cmd-a") == 1
                and #rows_with(buf, "cmd-b") == 1
                and #rows_with(buf, "cmd-late") == 1
        end, "both sealed batches and every tool header")
        pump(80)

        assert.is_true(
            row_of(buf, "batch-one") < header_row(buf, "cmd-late"),
            "batch-one stays above the later tool header"
        )
        assert.is_true(row_of(buf, "batch-two") < header_row(buf, "cmd-b"), "batch-two stays above its own tool header")
        assert.is_true(row_of(buf, "batch-one") < row_of(buf, "batch-two"), "sealed batches keep emission order")
        assert.are.equal(1, #rows_with(buf, "batch-one"), "batch-one is rendered exactly once")
        assert.are.equal(1, #rows_with(buf, "batch-two"), "batch-two is rendered exactly once")
    end)
end)
