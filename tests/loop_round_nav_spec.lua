-- Loop-round paging in the read-only preview (`[r` / `]r`).
--
-- A fresh loop's rounds open one at a time in the sub-session viewer. With the
-- loop's ledger rounds handed to `open_round` (`opts.rounds`), the preview pages
-- between them IN PLACE (same float, same buffer) and the float title carries
-- the adjacent rounds on its left (older) and right (newer) edge:
--
--   ` ‹ R1   read-only · Task · R2   R3 › `
--
-- Hermetic: Config.options.agent_dir and every transcript live under a temp
-- tree, and no real pi data or backend is touched. `nvim_open_win` works
-- headless, so the real float is opened and asserted.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")
local Notify = require("pi.notify")
local Viewer = require("pi.ui.subsession_viewer")

Config.setup({})

---@param ms? integer
local function pump(ms)
    vim.wait(ms or 50, function()
        return false
    end, 10)
end

---@param path string
---@param text string
local function write_transcript(path, text)
    local f = assert(io.open(path, "w"))
    f:write(vim.json.encode({ type = "message", message = { role = "user", content = "run the round" } }) .. "\n")
    f:write(vim.json.encode({
        type = "message",
        message = { role = "assistant", content = { { type = "text", text = text } } },
    }) .. "\n")
    f:close()
end

--- Flatten the float's title chunks into one string (a single-string title comes
--- back as a one-element chunk list, so the same reader handles both shapes).
---@param win integer
---@return string
local function title_text(win)
    local cfg = vim.api.nvim_win_get_config(win)
    local title = cfg.title
    if type(title) ~= "table" then
        return ""
    end
    local parts = {}
    for _, chunk in ipairs(title) do
        if type(chunk) == "table" then
            parts[#parts + 1] = type(chunk[1]) == "string" and chunk[1] or ""
        end
    end
    return table.concat(parts)
end

---@param buf integer
---@return string
local function buffer_text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

---@param buf integer
---@param lhs string
---@return table?
local function find_map(buf, lhs)
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
        if map.lhs == lhs then
            return map
        end
    end
    return nil
end

describe("loop round paging in the read-only preview", function()
    local tmp_root
    local workspace

    before_each(function()
        tmp_root = vim.fn.tempname() .. "-loop-round-nav"
        workspace = tmp_root .. "/workspace"
        vim.fn.mkdir(workspace, "p")
        Config.setup({})
        Config.options.agent_dir = tmp_root .. "/agent"
        Config.options.assistant_render = "classic"
        Manifest._reset()
    end)

    after_each(function()
        pcall(Viewer.close)
    end)

    --- Three rounds of one fresh loop, oldest -> newest, plus newest-first ledger
    --- descriptors (the shape `pi.loop.rounds()` returns).
    ---@return table newest_first, table by_iteration
    local function make_rounds()
        local by_iteration = {}
        local newest_first = {}
        for iteration = 1, 3 do
            local file = tmp_root .. "/round-" .. iteration .. ".jsonl"
            write_transcript(file, "round " .. iteration .. " answer")
            local descriptor = {
                loop_id = "loop-nav",
                iteration = iteration,
                title = "Nightly Task",
                status = "completed",
                round_session_id = "round-nav-" .. iteration,
                round_session_file = file,
                workspace = workspace,
            }
            by_iteration[iteration] = descriptor
            table.insert(newest_first, 1, descriptor)
        end
        return newest_first, by_iteration
    end

    it("normalises the rounds oldest-first and points at the opened round", function()
        local newest_first, by_iteration = make_rounds()
        Viewer.open_round(by_iteration[2], { cwd = workspace, rounds = newest_first })
        assert.is_true(Viewer.is_open())
        assert.are.same({ "R1", "R2", "R3" }, Viewer._rounds())
        assert.are.equal(2, Viewer._round_index())
        assert.is_true(Viewer._round_nav_available())
        Viewer.close()
    end)

    it("pages with ]r and [r in place, replacing the transcript", function()
        local newest_first, by_iteration = make_rounds()
        Viewer.open_round(by_iteration[1], { cwd = workspace, rounds = newest_first })
        pump(80)
        local win = Viewer._win()
        local buf = Viewer._history():buf()
        assert.is_truthy(buffer_text(buf):find("round 1 answer", 1, true))

        assert.is_true(Viewer.next_round())
        pump(80)
        assert.are.equal(2, Viewer._round_index())
        -- In place: same window, same buffer.
        assert.are.equal(win, Viewer._win())
        assert.are.equal(buf, Viewer._history():buf())
        assert.is_true(vim.api.nvim_win_is_valid(win))
        assert.is_truthy(buffer_text(buf):find("round 2 answer", 1, true))
        assert.is_falsy(buffer_text(buf):find("round 1 answer", 1, true))

        assert.is_true(Viewer.next_round())
        pump(80)
        assert.are.equal(3, Viewer._round_index())
        assert.is_truthy(buffer_text(buf):find("round 3 answer", 1, true))

        assert.is_true(Viewer.prev_round())
        pump(80)
        assert.are.equal(2, Viewer._round_index())
        assert.is_truthy(buffer_text(buf):find("round 2 answer", 1, true))
        Viewer.close()
    end)

    it("stops at both boundaries and says so instead of wrapping", function()
        local newest_first, by_iteration = make_rounds()
        local infos = {}
        local original_info = Notify.info
        Notify.info = function(msg)
            infos[#infos + 1] = msg
        end

        local ok, err = pcall(function()
            Viewer.open_round(by_iteration[1], { cwd = workspace, rounds = newest_first })
            pump(60)
            assert.is_false(Viewer.prev_round())
            assert.are.equal(1, Viewer._round_index())
            assert.are.equal(1, #infos)
            assert.is_truthy(infos[1]:find("oldest", 1, true))

            Viewer.next_round()
            Viewer.next_round()
            pump(60)
            assert.are.equal(3, Viewer._round_index())
            assert.is_false(Viewer.next_round())
            assert.are.equal(3, Viewer._round_index())
            assert.are.equal(2, #infos)
            assert.is_truthy(infos[2]:find("newest", 1, true))
        end)

        Notify.info = original_info
        pcall(Viewer.close)
        assert.is_true(ok, err)
    end)

    it("registers [r and ]r only for a multi-round loop preview", function()
        local newest_first, by_iteration = make_rounds()
        Viewer.open_round(by_iteration[1], { cwd = workspace, rounds = newest_first })
        local buf = Viewer._history():buf()
        local older = assert(find_map(buf, "[r"))
        local newer = assert(find_map(buf, "]r"))
        assert.is_function(older.callback)
        assert.is_function(newer.callback)
        -- The keymaps route into the public API, not a private closure.
        newer.callback()
        assert.are.equal(2, Viewer._round_index())
        Viewer.close()

        -- A single-round preview keeps today's behaviour: no paging keymaps.
        Viewer.open_round(by_iteration[1], { cwd = workspace, rounds = { by_iteration[1] } })
        assert.is_false(Viewer._round_nav_available())
        local solo_buf = Viewer._history():buf()
        assert.is_nil(find_map(solo_buf, "[r"))
        assert.is_nil(find_map(solo_buf, "]r"))
        Viewer.close()
    end)

    it("puts the adjacent rounds on the title edges and placeholders at the boundary", function()
        local newest_first, by_iteration = make_rounds()
        Viewer.open_round(by_iteration[2], { cwd = workspace, rounds = newest_first })
        local middle = title_text(Viewer._win())
        assert.is_truthy(middle:find("‹ R1", 1, true), middle)
        assert.is_truthy(middle:find("R3 ›", 1, true), middle)
        assert.is_truthy(middle:find("read-only", 1, true), middle)
        assert.is_truthy(middle:find("R2", 1, true), middle)

        Viewer.prev_round()
        pump(60)
        local oldest = title_text(Viewer._win())
        assert.is_falsy(oldest:find("‹ R", 1, true), oldest)
        assert.is_truthy(oldest:find("R2 ›", 1, true), oldest)

        Viewer.next_round()
        Viewer.next_round()
        pump(60)
        local newest = title_text(Viewer._win())
        assert.is_truthy(newest:find("‹ R2", 1, true), newest)
        assert.is_falsy(newest:find("R%d+ ›", 1), newest)
        Viewer.close()
    end)

    it("keeps the plain title and no paging keymaps for a normal preview", function()
        local file = tmp_root .. "/plain.jsonl"
        write_transcript(file, "plain answer")
        Viewer.open("plain-child", { cwd = workspace, session_file = file, name = "Plain Worker" })
        assert.is_true(Viewer.is_open())
        assert.are.equal(" Plain Worker ", title_text(Viewer._win()))
        local buf = Viewer._history():buf()
        assert.is_nil(find_map(buf, "[r"))
        assert.is_nil(find_map(buf, "]r"))
        assert.is_false(Viewer._round_nav_available())
        Viewer.close()
    end)
end)
