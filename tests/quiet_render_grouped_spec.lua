-- Grouped (quiet) assistant render: runs of consecutive thinking/tool events.
--
-- `assistant_render = "grouped"` presents a maximal run of consecutive
-- thinking/tool events as ONE summary row plus pinned rows (failed calls,
-- edit/write diffstats). `<Tab>` on the summary row swaps in the original
-- member blocks and collapses them again without losing anything.
--
-- Fixture: the canonical agentic turn (4 assistant messages, 3 thinking
-- blocks, 2 reads, 1 grep, 2 bash calls - one failing -, 1 edit, prose and a
-- completion marker), driven through the REAL History module.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local TAB = 941

local function pump(ms)
    vim.wait(ms or 60, function()
        return false
    end)
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function text_of(h)
    return table.concat(lines_of(h), "\n")
end

--- Rows (0-indexed) whose text contains `sub` (plain match).
local function rows_with(h, sub)
    local out = {}
    for i, l in ipairs(lines_of(h)) do
        if l:find(sub, 1, true) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

--- Rows starting with `prefix` (multi-byte safe, unlike a byte compare).
local function count_prefix(h, prefix)
    local n = 0
    for _, l in ipairs(lines_of(h)) do
        if vim.startswith(l, prefix) then
            n = n + 1
        end
    end
    return n
end

--- Prefix of a classic tool block header (`<fold><icon> <name>`).
local function block_prefix(tool_name)
    local renderer = Tools.get_renderer(tool_name)
    local prefix = renderer and renderer.always_expanded and Tools.GLYPHS.INDENT or Tools.GLYPHS.FOLD_OPEN
    return prefix .. Tools.get_tool_icon(tool_name)
end

--- Rows of a rendered tool block header, whichever fold glyph it carries (a
--- member block may auto-collapse itself inside an expanded run).
local function header_rows(h, tool_name)
    local open_prefix = Tools.GLYPHS.FOLD_OPEN .. Tools.get_tool_icon(tool_name)
    local close_prefix = Tools.GLYPHS.FOLD_CLOSE .. Tools.get_tool_icon(tool_name)
    local indent_prefix = Tools.GLYPHS.INDENT .. Tools.get_tool_icon(tool_name)
    local out = {}
    for i, l in ipairs(lines_of(h)) do
        if vim.startswith(l, open_prefix) or vim.startswith(l, close_prefix) or vim.startswith(l, indent_prefix) then
            out[#out + 1] = i - 1
        end
    end
    return out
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
    pump(60)
    return win
end

--- A short float so growing pinned rows must auto-follow the bottom.
---@param h pi.ChatHistory
---@return integer
local function open_small_window(h)
    local win = vim.api.nvim_open_win(h:buf(), false, {
        relative = "editor",
        row = 1,
        col = 1,
        width = 100,
        height = 8,
        style = "minimal",
    })
    h:set_win(win)
    pump(60)
    return win
end

local function txt(s)
    return { content = { { type = "text", text = s } } }
end

local bash_cmd = "bun test tests/auth_spec.lua"
local bash_fail = txt(table.concat({
    "bun test v1.1.20",
    "",
    "(auth) refresh token",
    "  ✓ accepts a valid token",
    "  ✗ rejects an expired token",
    "    Expected: 401",
    "    Received: 200",
    " 44 pass",
    " 1 fail",
}, "\n"))
local bash_pass = txt("bun test v1.1.20\n\n 45 pass\n 0 fail\nRan 45 tests across 1 file. [1.05s]")

--- The canonical turn. Every structural event is followed by a pump so the
--- scheduled callbacks run in dispatch order.
---@param h pi.ChatHistory
local function build_turn(h)
    local T = os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 41, sec = 0 }) * 1000
    h:add_user_message("Fix the failing auth spec and verify it.", T, 0, nil)
    pump()

    h:on_agent_start(T)
    pump()
    h:on_thinking_start()
    pump()
    h:on_thinking_delta("The failure points at refreshToken in the middleware.")
    pump()
    h:on_thinking_end()
    pump()
    h:on_text_delta("I'll look at the failing spec and the auth module first.")
    pump()

    h:on_tool_start("read", "read-1", { path = "tests/auth_spec.lua" })
    pump()
    h:on_tool_end("read", "read-1", txt("1→local auth = require('auth')\n... 41 more lines ..."), false)
    pump()
    h:on_tool_start("grep", "grep-1", { pattern = "refreshToken", path = "src" })
    pump()
    h:on_tool_end("grep", "grep-1", txt("src/auth.ts:42:  const refreshToken = req.body.refreshToken"), false)
    pump()
    h:on_tool_start("read", "read-2", { path = "src/auth.ts" })
    pump()
    h:on_tool_end("read", "read-2", txt("1→import ...\n... 78 more lines ..."), false)
    pump()

    h:on_agent_start(T)
    pump()
    h:on_thinking_start()
    pump()
    h:on_thinking_delta("refreshToken is read without checking expiry.")
    pump()
    h:on_thinking_end()
    pump()
    h:on_text_delta("The middleware reads the token but never checks its expiry.")
    pump()
    h:on_tool_start("bash", "bash-1", { command = bash_cmd })
    pump()
    h:on_tool_end("bash", "bash-1", bash_fail, true)
    pump()
    h:on_tool_start("edit", "edit-1", {
        path = "src/auth.ts",
        edits = {
            {
                oldText = "const payload = verify(refreshToken)\nif (!payload) return res.status(401)",
                newText = "const payload = verify(refreshToken)\nif (!payload || payload.exp * 1000 < Date.now()) {\n  return res.status(401)\n}",
            },
            {
                oldText = "  return next()",
                newText = "  return next() // safe",
            },
        },
    })
    pump()
    h:on_tool_end("edit", "edit-1", txt("Successfully replaced 2 blocks in src/auth.ts."), false)
    pump()

    h:on_agent_start(T)
    pump()
    h:on_thinking_start()
    pump()
    h:on_thinking_delta("Rerun the test suite to confirm the fix.")
    pump()
    h:on_thinking_end()
    pump()
    h:on_tool_start("bash", "bash-2", { command = bash_cmd })
    pump()
    h:on_tool_end("bash", "bash-2", bash_pass, false)
    pump()

    h:on_agent_start(T)
    pump()
    h:on_text_delta("Both tests pass now. The middleware rejects expired refresh tokens with a 401.")
    pump()
    h:on_agent_end("Completed", { rate = { tokens = 870, secs = 15 } })
    pump(120)
end

describe("grouped render: runs", function()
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

    it("folds each run into one summary row and pins failures and edits", function()
        local h = History.new(TAB)
        open_window(h)
        build_turn(h)

        local lines = lines_of(h)
        local fold_close = Tools.GLYPHS.FOLD_CLOSE
        local label = Config.options.labels.agent_response

        assert.are.equal(1, #rows_with(h, label), "the assistant is labelled once per turn")
        assert.is_true(#lines <= 25, "quiet turn stays under 25 rows, got " .. #lines)

        local summaries = count_prefix(h, fold_close)
        assert.are.equal(3, summaries, "one collapsed summary row per run")
        local text = text_of(h)
        assert.is_truthy(text:find("▸ 1 thought", 1, true), "thinking-only run summary")
        assert.is_truthy(text:find("2 reads, grep", 1, true), "tool breakdown counts repeats")
        assert.is_truthy(text:find("1 failed", 1, true), "failed calls are counted")
        assert.are.equal(3, #h._runs, "prose splits the turn into three runs")

        -- Pinned rows: the failed bash call and the edit, both visible while
        -- the run is collapsed.
        local failures = rows_with(h, Config.options.labels.tool_failure)
        assert.is_true(#failures >= 1, "failed call is pinned")
        local pinned_failure = table.concat(lines, "\n")
        assert.is_truthy(
            pinned_failure:find("— rejects an expired token", 1, true),
            "first error line is pinned with a duplicate failure mark stripped"
        )
        assert.is_nil(pinned_failure:find("— ✗ rejects", 1, true), "no duplicate failure mark in the reason")
        local edit_rows = rows_with(h, "src/auth.ts  +")
        assert.are.equal(1, #edit_rows, "edit is pinned with its diffstat")
        assert.is_truthy(lines[edit_rows[1] + 1]:find("+4 -2", 1, true), "diffstat counts every replacement")

        -- The member blocks are NOT in the buffer while the run is collapsed.
        -- (bash has a fold prefix; edit is always_expanded so its pinned row
        -- shares the indent+icon prefix — assert its diff body is absent.)
        assert.are.equal(0, count_prefix(h, block_prefix("bash")))
        assert.are.equal(0, #rows_with(h, "+   return next() // safe"), "edit diff body hidden while collapsed")
        assert.are.equal(0, count_prefix(h, "$ "), "no bash block header while collapsed")

        h:clear()
    end)

    it("expands on <Tab> and restores the exact collapsed view", function()
        local h = History.new(TAB + 1)
        local win = open_window(h)
        build_turn(h)

        local collapsed = lines_of(h)
        local summary_row = rows_with(h, "2 bash, edit")[1]
        assert.is_truthy(summary_row, "summary row present")
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "<Tab> on the summary row toggles the run")

        local expanded = lines_of(h)
        assert.is_true(#expanded > #collapsed, "expanded view shows the member blocks")
        assert.are.equal(2, #header_rows(h, "bash"), "both bash block headers restored")
        assert.are.equal(1, #rows_with(h, Config.options.labels.thinking .. " Thought"), "thinking header restored")
        assert.are.equal(1, #header_rows(h, "edit"), "edit block header restored")
        assert.are.equal(1, #rows_with(h, "+   return next() // safe"), "edit diff restored")
        -- <Tab> on a member row must reach that block, not the run.
        local member_row = header_rows(h, "bash")[1]
        vim.api.nvim_win_set_cursor(win, { member_row + 1, 0 })
        assert.is_false(h:toggle_run_block(), "a member row is not the run's toggle target")

        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "second <Tab> collapses again")
        assert.are.same(collapsed, lines_of(h), "collapse restores the pinned view byte for byte")

        h:clear()
    end)

    it("ignores live updates while collapsed and lands the final result", function()
        local h = History.new(TAB + 2)
        local win = open_window(h)
        h:on_agent_start(os.time())
        pump()
        h:on_tool_start("bash", "live-1", { command = "make test" })
        pump()
        local collapsed = lines_of(h)
        assert.are.equal(1, count_prefix(h, Tools.GLYPHS.FOLD_CLOSE), "run is collapsed while streaming")

        h:on_tool_update("bash", "live-1", {
            partialResult = { content = { { type = "text", text = "partial line one" } } },
        })
        pump(120)
        assert.are.same(collapsed, lines_of(h), "a hidden run never takes a live update")
        h:on_thinking_delta("hidden thinking")
        pump(120)

        h:on_tool_end("bash", "live-1", txt("final output line"), false)
        pump()
        assert.are.equal(0, #rows_with(h, "partial line one"), "partial output stays out of the collapsed run")
        assert.are.equal(0, #rows_with(h, "final output line"), "final output stays out of the collapsed run")

        local summary_row = rows_with(h, Tools.GLYPHS.FOLD_CLOSE)[1]
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block())
        assert.are.equal(1, #rows_with(h, "final output line"), "the final result is in the expanded view")

        h:clear()
    end)

    it("includes runs in set_blocks_expanded", function()
        local h = History.new(TAB + 3)
        open_window(h)
        build_turn(h)

        local collapsed = lines_of(h)
        assert.is_true(h:set_blocks_expanded(true), "expanding all changes state")
        local expanded = lines_of(h)
        assert.is_true(#expanded > #collapsed, "runs expand with the global toggle")
        for _, run in ipairs(h._runs) do
            assert.is_true(run.expanded, "every run is expanded")
        end

        assert.is_true(h:set_blocks_expanded(false))
        assert.are.same(collapsed, lines_of(h), "collapsing all restores the pinned views")

        h:clear()
    end)

    it("copies the run's member content, not the summary line", function()
        local h = History.new(TAB + 4)
        open_window(h)
        build_turn(h)

        local summary_row = rows_with(h, "2 bash, edit")[1]
        assert.is_truthy(summary_row, "summary row present")
        local target = h:copy_target_at(summary_row)
        assert.is_truthy(target, "the summary row has a copy target")
        assert.are.equal("run", target.kind)
        assert.is_true(#target.text > 0, "copy text is not empty")
        assert.is_truthy(target.text:find(bash_cmd, 1, true), "member command is part of the copy")
        assert.is_truthy(target.text:find("+   return next() // safe", 1, true), "member diff is part of the copy")
        assert.is_nil(target.text:find(" 2 bash, edit", 1, true), "the summary line is not the copy source")

        h:clear()
    end)

    it("keeps a following prose message intact when a live run was expanded", function()
        local h = History.new(TAB + 6)
        local win = open_window(h)
        h:on_agent_start(os.time())
        pump()
        h:on_tool_start("read", "r1", { path = "src/auth.ts" })
        pump()
        h:on_tool_end("read", "r1", txt("1→x"), false)
        pump()

        local summary_row = rows_with(h, Tools.GLYPHS.FOLD_CLOSE)[1]
        assert.is_truthy(summary_row, "run is collapsed while streaming")
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "a live run can be expanded")
        local run = h._runs[1]
        assert.is_false(run.hidden, "run is visible after the toggle")

        h:on_text_delta("prose after the run")
        pump()
        assert.are.equal(1, #rows_with(h, "prose after the run"), "prose rendered below the run")
        assert.is_true(run.sealed, "prose seals the run")
        assert.is_false(run.hidden, "an expanded run stays open when sealed")

        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "the sealed run still collapses")
        assert.are.equal(1, #rows_with(h, "prose after the run"), "prose survives the collapse")

        h:clear()
    end)

    it("lets a member block keep its own <Tab> toggle inside an expanded run", function()
        local h = History.new(TAB + 7)
        local win = open_window(h)
        h:on_agent_start(os.time())
        pump()
        local output = table.concat({ "line1", "line2", "line3", "line4", "line5", "line6", "line7" }, "\n")
        h:on_tool_start("bash", "b1", { command = "cmd" })
        pump()
        h:on_tool_end("bash", "b1", txt(output), false)
        pump()

        local summary_row = rows_with(h, Tools.GLYPHS.FOLD_CLOSE)[1]
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "run expands")

        local block = h._tool_blocks["b1"]
        assert.is_truthy(block and block.collapsed_inner_lines, "bash output block auto-collapsed inside the run")
        local header_row = header_rows(h, "bash")[1]
        assert.is_truthy(header_row, "bash header restored by the run")
        vim.api.nvim_win_set_cursor(win, { header_row + 1, 0 })
        assert.is_true(h:toggle_tool_block(), "the member block toggles on its own")
        assert.is_true(block.expanded, "member block expanded")
        assert.is_true(#rows_with(h, "line7") > 0, "the block's output is visible")
        assert.is_true(h:toggle_tool_block(), "and collapses again")
        assert.is_false(block.expanded, "member block collapsed")

        h:clear()
    end)

    it("follows the bottom as collapsed pinned rows grow during a live run", function()
        local h = History.new(TAB + 8)
        local win = open_small_window(h)
        h:add_user_message("Update eight files.", os.time() * 1000, 0, nil)
        pump()
        h:on_agent_start(nil)
        pump()
        for i = 1, 8 do
            local id = "live-edit-" .. i
            h:on_tool_start("edit", id, {
                path = "src/file" .. i .. ".ts",
                edits = { { oldText = "a", newText = "b" } },
            })
            pump(80)
            h:on_tool_end("edit", id, txt("Successfully replaced 1 block"), false)
            pump(80)
        end

        local total = vim.api.nvim_buf_line_count(h:buf())
        local last_visible = vim.api.nvim_win_call(win, function()
            return vim.fn.line("w$")
        end)
        local cursor_line = vim.api.nvim_win_get_cursor(win)[1]
        assert.are.equal(total, last_visible, "the live window follows the growing pinned rows")
        assert.are.equal(total, cursor_line, "the cursor stays parked on the last line")
        assert.is_true(h._auto_follow, "follow stays enabled")

        h:on_agent_end("Completed", nil)
        pump(120)
        h:clear()
    end)

    it("keeps the classic layout when assistant_render = 'classic'", function()
        Config.options.assistant_render = "classic"
        local h = History.new(TAB + 5)
        open_window(h)
        build_turn(h)

        assert.are.equal(0, #h._runs, "classic mode opens no runs")
        local summaries = 0
        for _, line in ipairs(lines_of(h)) do
            if
                vim.startswith(line, Tools.GLYPHS.FOLD_CLOSE)
                and line:sub(#Tools.GLYPHS.FOLD_CLOSE + 1):match("^%d+ step")
            then
                summaries = summaries + 1
            end
        end
        assert.are.equal(0, summaries, "no summary rows")
        assert.are.equal(4, #rows_with(h, Config.options.labels.agent_response), "one label per assistant message")
        assert.is_truthy(text_of(h):find(bash_cmd, 1, true), "bash block renders normally")

        h:clear()
    end)
end)
