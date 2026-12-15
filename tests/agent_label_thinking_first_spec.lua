-- Assistant label ordering for thinking-first turns.
--
-- Chat opens the assistant block lazily (`_ensure_assistant_block_open`).
-- Text and tool starts did that, but thinking_start did not: a reasoning
-- model's first thinking event opened the grouped run (or classic thinking
-- block) before any label existed, and the first tool call appended the label
-- BELOW that content once at the buffer end. The label must be rendered
-- before the thinking event creates its run/block.

local Config = require("pi.config")
local Chat = require("pi.ui.chat")

local function pump(ms)
    vim.wait(ms or 80, function()
        return false
    end)
end

---@param chat pi.Chat
---@return string[]
local function lines_of(chat)
    return vim.api.nvim_buf_get_lines(chat._history:buf(), 0, -1, false)
end

---@param chat pi.Chat
---@param sub string
---@return integer?
local function row_with(chat, sub)
    for i, line in ipairs(lines_of(chat)) do
        if line:find(sub, 1, true) then
            return i - 1
        end
    end
    return nil
end

---@param chat pi.Chat
---@param sub string
---@return integer
local function count_with(chat, sub)
    local n = 0
    for _, line in ipairs(lines_of(chat)) do
        if line:find(sub, 1, true) then
            n = n + 1
        end
    end
    return n
end

describe("assistant label before thinking-first content", function()
    local saved ---@type table<string, any>
    local chat ---@type pi.Chat?
    local win ---@type integer?
    local tab = 0

    --- Open a window on the chat history so live-run rendering has a width.
    ---@param c pi.Chat
    local function open_history_window(c)
        win = vim.api.nvim_open_win(c._history:buf(), false, {
            relative = "editor",
            row = 1,
            col = 1,
            width = 100,
            height = 40,
            style = "minimal",
        })
        c._history:set_win(win)
        pump(40)
    end

    before_each(function()
        saved = {
            render = Config.options.render,
            assistant_render = Config.options.assistant_render,
            show_thinking = Config.options.show_thinking,
            turn_separator = Config.options.turn_separator,
            turn_stats = Config.options.turn_stats,
        }
        Config.options.render = { engine = "builtin" }
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    after_each(function()
        if chat then
            pcall(function()
                chat._disarm_abort_esc(chat)
            end)
            if win and vim.api.nvim_win_is_valid(win) then
                pcall(vim.api.nvim_win_close, win, true)
            end
            pcall(function()
                vim.api.nvim_buf_delete(chat._history:buf(), { force = true })
            end)
            pcall(function()
                vim.api.nvim_buf_delete(chat._prompt:buf(), { force = true })
            end)
            chat = nil
            win = nil
        end
        for key, value in pairs(saved) do
            Config.options[key] = value
        end
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    --- Drive the live manager event order for a thinking-first turn whose
    --- tools all finish while the run stays open waiting for the next model
    --- call. Returns the chat and the rendered label/summary rows.
    local function build_thinking_first_turn()
        tab = tab + 1
        local c = Chat.new(tab, "side", {
            send = function()
                return true
            end,
        })
        chat = c
        open_history_window(c)
        local ts = os.time({ year = 2025, month = 12, day = 15, hour = 14, min = 46, sec = 0 }) * 1000
        c:on_agent_start(nil, 0)
        c:on_message_start({ message = { role = "assistant", content = {}, timestamp = ts } })
        c:on_thinking_start()
        pump()
        c:on_thinking_delta("Inspect the repo before changing it.")
        pump()
        c:on_thinking_end()
        pump()
        c:on_tool_start("read", "r1", { path = "README.md" })
        pump()
        c:on_tool_end("read", "r1", { content = { { type = "text", text = "x" } } }, false)
        pump()
        c:on_tool_start("bash", "b1", { command = "git status" })
        pump()
        c:on_tool_end("bash", "b1", { content = { { type = "text", text = "ok" } } }, false)
        pump()
        return c
    end

    it("renders the label above a grouped run opened by thinking", function()
        Config.options.assistant_render = "grouped"
        local c = build_thinking_first_turn()
        local label_row = row_with(c, "14:46")
        local summary_row = row_with(c, "3 steps · read, bash · 1 thought")
        assert.is_not_nil(label_row, "agent label rendered")
        assert.is_not_nil(summary_row, "grouped run summary rendered")
        assert.is_true(label_row < summary_row, "the agent label sits above the grouped run")
        assert.are.equal(1, count_with(c, Config.options.labels.agent_response), "one agent label for the turn")

        -- The open run keeps its live activity row under the summary rather
        -- than under the stranded label.
        local run = c._history._runs[1]
        assert.is_not_nil(run and run.live_lines, "the open run has a live activity row")
        local pos = vim.api.nvim_buf_get_extmark_by_id(c._history:buf(), c._history:ns(), run.live_lines, {
            details = true,
        })
        assert.are.equal(summary_row, pos[1], "the live activity row stays anchored on the summary row")
        local virt = pos[3] and pos[3].virt_lines or {}
        assert.are.equal(1, #virt)
        local text = {}
        for _, chunk in ipairs(virt[1]) do
            text[#text + 1] = chunk[1]
        end
        assert.is_truthy(table.concat(text):find("working…", 1, true), "the live row still shows working…")
    end)

    it("renders the label above a classic thinking block", function()
        Config.options.assistant_render = "classic"
        local c = build_thinking_first_turn()
        local label_row = row_with(c, "14:46")
        local thought_row = row_with(c, Config.options.labels.thinking .. " Thought")
        assert.is_not_nil(label_row, "agent label rendered")
        assert.is_not_nil(thought_row, "classic thinking block rendered")
        assert.is_true(label_row < thought_row, "the agent label sits above the thinking block")
        assert.are.equal(1, count_with(c, Config.options.labels.agent_response), "one agent label for the message")
    end)

    it("keeps a single grouped label across a later thinking block of the same turn", function()
        Config.options.assistant_render = "grouped"
        local c = build_thinking_first_turn()
        c:on_message_start({
            message = { role = "assistant", content = {}, timestamp = os.time() * 1000 },
        })
        c:on_thinking_start()
        pump()
        c:on_thinking_delta("Second thought.")
        pump()
        c:on_thinking_end()
        pump()
        local summary_row = row_with(c, "steps")
        local label_row = row_with(c, Config.options.labels.agent_response)
        assert.is_not_nil(summary_row, "run summary still rendered")
        assert.is_not_nil(label_row, "label still rendered")
        assert.is_true(label_row < summary_row, "the label stays above the run")
        assert.are.equal(1, count_with(c, Config.options.labels.agent_response), "no duplicate label")
    end)
end)
