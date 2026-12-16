-- Structural performance contract for grouped assistant rendering.
--
-- These pin the invariants that make a collapsed run cheap, without any
-- wall-clock budget (a millisecond assertion flakes under load; API call
-- counts and buffer geometry do not):
--
--   * a collapsed run's member events do not render member blocks or create
--     member extmarks in the buffer;
--   * the API work of a collapsed run scales linearly with the number of
--     events (not with events x rows);
--   * expanding/collapsing all blocks does not re-scan every run snapshot per
--     member block (`get_extmarks` stays 0);
--   * a live tool update inside an expanded run does not re-capture the whole
--     run (`get_extmarks` stays 0).

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local TAB = 971

local function pump(ms)
    vim.wait(ms or 40, function()
        return false
    end)
end

local function open_window(h)
    local win = vim.api.nvim_open_win(h:buf(), false, {
        relative = "editor",
        row = 1,
        col = 1,
        width = 100,
        height = 40,
        style = "minimal",
    })
    h:set_win(win)
    pump(40)
    return win
end

local function txt(s)
    return { content = { { type = "text", text = s } } }
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function count_prefix(h, prefix)
    local n = 0
    for _, l in ipairs(lines_of(h)) do
        if vim.startswith(l, prefix) then
            n = n + 1
        end
    end
    return n
end

--- Count API calls made while `fn` runs (wrapping restored afterwards).
--- `target_buf` limits get_extmarks counting to that buffer, so a materialize
--- scratch pass does not masquerade as a full-run scan of the real buffer.
local function count_api(fn, target_buf)
    local counts = { set_lines = 0, set_text = 0, get_extmarks = 0, set_extmark = 0 }
    local saved = {
        set_lines = vim.api.nvim_buf_set_lines,
        set_text = vim.api.nvim_buf_set_text,
        get_extmarks = vim.api.nvim_buf_get_extmarks,
        set_extmark = vim.api.nvim_buf_set_extmark,
    }
    vim.api.nvim_buf_set_lines = function(...)
        counts.set_lines = counts.set_lines + 1
        return saved.set_lines(...)
    end
    vim.api.nvim_buf_set_text = function(...)
        counts.set_text = counts.set_text + 1
        return saved.set_text(...)
    end
    vim.api.nvim_buf_get_extmarks = function(buf, ...)
        if target_buf == nil or buf == target_buf then
            counts.get_extmarks = counts.get_extmarks + 1
        end
        return saved.get_extmarks(buf, ...)
    end
    vim.api.nvim_buf_set_extmark = function(...)
        counts.set_extmark = counts.set_extmark + 1
        return saved.set_extmark(...)
    end
    local ok, err = pcall(fn)
    vim.api.nvim_buf_set_lines = saved.set_lines
    vim.api.nvim_buf_set_text = saved.set_text
    vim.api.nvim_buf_get_extmarks = saved.get_extmarks
    vim.api.nvim_buf_set_extmark = saved.set_extmark
    if not ok then
        error(err)
    end
    return counts
end

--- Drive a hidden (collapsed) single run with `steps` tool calls, one bash
--- call per step, returning the API counts accumulated during the events.
local function hidden_run_api_counts(steps)
    local h = History.new(TAB + steps)
    local win = open_window(h)
    h:on_agent_start(os.time())
    pump()
    local counts
    local function run()
        for i = 1, steps do
            local id = "bash-" .. i
            h:on_tool_start("bash", id, { command = "make test " .. i })
            pump()
            h:on_tool_end("bash", id, txt("line one\nline two\nline three"), false)
            pump()
        end
    end
    -- Drive the first event outside the window (opens the run + its pinned
    -- view), then count the steady-state events.
    h:on_tool_start("bash", "warm", { command = "warm" })
    pump()
    h:on_tool_end("bash", "warm", txt("warm output"), false)
    pump()
    counts = count_api(run, h:buf())
    local lines = lines_of(h)
    local ems = vim.api.nvim_buf_get_extmarks(h:buf(), -1, 0, -1, { details = false })
    vim.api.nvim_win_close(win, true)
    h:clear()
    return counts, lines, #ems
end

--- Drive a hidden (collapsed) single run with `steps` distinct-file edit
--- calls (one edit per file), returning the API counts accumulated during
--- the edits after a warm event opens the run and its pinned ledger.
local function hidden_edit_run_api_counts(steps)
    local h = History.new(TAB + 100 + steps)
    local win = open_window(h)
    h:on_agent_start(os.time())
    pump()
    local counts
    local function run()
        for i = 1, steps do
            local id = "edit-" .. i
            h:on_tool_start("edit", id, {
                path = "src/dir/file" .. i .. ".ts",
                edits = { { oldText = "local a = 1", newText = "local a = 2" } },
            })
            pump()
            h:on_tool_end("edit", id, txt("ok"), false)
            pump()
        end
    end
    h:on_tool_start("bash", "warm", { command = "warm" })
    pump()
    h:on_tool_end("bash", "warm", txt("warm output"), false)
    pump()
    counts = count_api(run, h:buf())
    local lines = lines_of(h)
    local ems = vim.api.nvim_buf_get_extmarks(h:buf(), -1, 0, -1, { details = false })
    vim.api.nvim_win_close(win, true)
    h:clear()
    return counts, lines, #ems
end

describe("grouped render: structural performance contract", function()
    before_each(function()
        Config.options.render = { engine = "builtin" }
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        Config.options.assistant_render = "grouped"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    after_each(function()
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    it("keeps member blocks out of the buffer while a run is collapsed", function()
        local h = History.new(TAB)
        local win = open_window(h)
        h:on_agent_start(os.time())
        pump()
        h:on_tool_start("bash", "b1", { command = "cmd-one" })
        pump()
        h:on_tool_end("bash", "b1", txt("out-one"), false)
        pump()
        h:on_tool_start("edit", "e1", {
            path = "src/a.lua",
            edits = { { oldText = "local x = 1", newText = "local x = 2" } },
        })
        pump()
        h:on_tool_end("edit", "e1", txt("ok"), false)
        pump()

        local lines = lines_of(h)
        assert.are.equal(0, count_prefix(h, Tools.GLYPHS.FOLD_OPEN .. Tools.get_tool_icon("bash")), "no bash block")
        assert.is_true(#lines <= 8, "collapsed run stays tiny, got " .. #lines)

        vim.api.nvim_win_close(win, true)
        h:clear()
    end)

    it("scales collapsed-run API work linearly, with no member extmark churn", function()
        local c20, lines20, ems20 = hidden_run_api_counts(20)
        local c40, lines40, ems40 = hidden_run_api_counts(40)

        -- Buffer geometry stays small and ~constant (summary + pinned), not
        -- proportional to the rendered member rows.
        assert.is_true(#lines20 <= 12, "20-step collapsed run stays small, got " .. #lines20)
        assert.is_true(#lines40 <= 12, "40-step collapsed run stays small, got " .. #lines40)
        assert.is_true(ems40 < 60, "collapsed run extmarks stay bounded, got " .. ems40)
        assert.are.equal(0, c20.get_extmarks, "collapsed events never scan extmarks")
        assert.are.equal(0, c40.get_extmarks, "collapsed events never scan extmarks")

        -- Doubling the step count at most doubles the API work (the old
        -- show/capture/hide path grew quadratically with run rows x marks).
        local function linear_ratio(key)
            local a = c20[key]
            local b = c40[key]
            if a == 0 then
                return b == 0 and 1 or math.huge
            end
            return b / a
        end
        assert.is_true(linear_ratio("set_lines") <= 2.6, "set_lines scales linearly")
        assert.is_true(linear_ratio("set_text") <= 2.6, "set_text scales linearly")
        assert.is_true(linear_ratio("set_extmark") <= 2.6, "set_extmark scales linearly")
        -- A collapsed event must not create a member extmark per tool line.
        assert.is_true(c40.set_extmark <= 12 * 40, "no per-row extmark churn while collapsed")
        assert.is_true(ems20 <= 60 and ems40 <= 60, ("collapsed extmark count bounded: %d / %d"):format(ems20, ems40))
    end)

    it("bounds rows and extmarks for a 40-file collapsed ledger", function()
        local c20, lines20, ems20 = hidden_edit_run_api_counts(20)
        local c40, lines40, ems40 = hidden_edit_run_api_counts(40)

        -- Measured composition: label + blank + summary + prefix header +
        -- 10 file rows + cap row + trailing blank = 16 rows, independent of
        -- whether the run touched 20 or 40 distinct files.
        assert.are.equal(16, #lines20, "20-file collapsed ledger stays at 16 rows")
        assert.are.equal(16, #lines40, "40-file collapsed ledger stays at 16 rows")
        assert.are.equal(
            Tools.GLYPHS.INDENT .. "⋯ +30 more files",
            lines40[15],
            "the cap row counts the 30 hidden files"
        )
        assert.are.equal(0, c20.get_extmarks, "collapsed ledger events never scan extmarks")
        assert.are.equal(0, c40.get_extmarks, "collapsed ledger events never scan extmarks")
        assert.is_true(ems20 <= 40, ("20-file collapsed extmarks stay bounded: %d"):format(ems20))
        assert.is_true(ems40 <= 40, ("40-file collapsed extmarks stay bounded: %d"):format(ems40))

        local function linear_ratio(key)
            local a = c20[key]
            local b = c40[key]
            if a == 0 then
                return b == 0 and 1 or math.huge
            end
            return b / a
        end
        assert.is_true(linear_ratio("set_lines") <= 2.6, "set_lines scales linearly with file count")
        assert.is_true(linear_ratio("set_text") <= 2.6, "set_text scales linearly with file count")
        assert.is_true(linear_ratio("set_extmark") <= 2.6, "set_extmark scales linearly with file count")
        assert.is_true(c40.set_extmark <= 32 * 40, "no per-row extmark churn while collapsed")
    end)

    it("expands every block without per-block run snapshot scans", function()
        local h = History.new(TAB + 1)
        local win = open_window(h)
        h:on_agent_start(os.time())
        pump()
        for i = 1, 6 do
            local id = "bash-" .. i
            h:on_tool_start("bash", id, { command = "cmd-" .. i })
            pump()
            h:on_tool_end("bash", id, txt("output-1\noutput-2\noutput-3\noutput-4\noutput-5"), false)
            pump()
        end
        local run = h._runs[1]
        assert.is_truthy(run, "run opened")

        local counts = count_api(function()
            h:set_blocks_expanded(true)
        end, h:buf())
        assert.are.equal(0, counts.get_extmarks, "expand-all does not scan run snapshots")
        assert.is_true(run.expanded, "run expanded")
        assert.is_true(#lines_of(h) > 10, "member rows rendered")

        local collapse_counts = count_api(function()
            h:set_blocks_expanded(false)
        end, h:buf())
        -- Collapse captures the run's expanded view ONCE for the whole run
        -- (not once per member block as the old per-block snapshot refresh did).
        assert.is_true(
            collapse_counts.get_extmarks <= 1,
            "collapse-all captures at most once per run, got " .. collapse_counts.get_extmarks
        )

        vim.api.nvim_win_close(win, true)
        h:clear()
    end)

    it("applies a live tool update in an expanded run without a full capture", function()
        local h = History.new(TAB + 2)
        local win = open_window(h)
        h:on_agent_start(os.time())
        pump()
        h:on_tool_start("bash", "live", { command = "make" })
        pump()

        local run = h._runs[1]
        assert.is_true(h:_run_set_expanded(run, true), "run expands")
        local counts = count_api(function()
            h:on_tool_update("bash", "live", {
                partialResult = { content = { { type = "text", text = "streaming now" } } },
            })
            h:_flush_stream()
            pump()
        end, h:buf())
        assert.are.equal(0, counts.get_extmarks, "live update does not re-capture the run")
        local found = false
        for _, line in ipairs(lines_of(h)) do
            if line:find("streaming now", 1, true) then
                found = true
            end
        end
        assert.is_true(found, "live update rendered in the expanded run")

        vim.api.nvim_win_close(win, true)
        h:clear()
    end)
end)
