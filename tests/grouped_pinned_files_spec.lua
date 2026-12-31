-- Grouped (quiet) render: the per-file pinned ledger.
--
-- A collapsed run's inner rows are now one row per distinct changed file
-- (successful edit/write calls summed, first-appearance order), behind an
-- optional common-directory header row and followed by an optional cap row.
-- Failing calls stay one-row-per-call first, unchanged, and never contribute
-- to any file row. These specs drive the real History module and pin the
-- rendering, extmark spans, failure/cap rules, `<Tab>`, `gf`, copy, live
-- follow, the pinned-path map, and the replay path.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local TAB = 2110
local BASE = 1750000000000
local NS = vim.api.nvim_create_namespace("pi-chat")
local FILE_INDENT = Tools.GLYPHS.INDENT .. "  "

---@param ms integer?
local function pump(ms)
    vim.wait(ms or 10, function()
        return false
    end)
end

---@param pred fun(): boolean
---@param what string
local function wait_for(pred, what)
    assert.is_true(vim.wait(10000, pred, 5), "timed out waiting for " .. what)
    pump(10)
end

---@param h pi.ChatHistory
---@return string[]
local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

--- Rows (0-indexed) whose text contains `sub` (plain match).
---@param h pi.ChatHistory
---@param sub string
---@return integer[]
local function rows_with(h, sub)
    local out = {}
    for i, line in ipairs(lines_of(h)) do
        if line:find(sub, 1, true) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

--- Rows of a rendered tool block header, whichever fold glyph it carries.
---@param h pi.ChatHistory
---@param tool_name string
---@return integer[]
local function header_rows(h, tool_name)
    local open_prefix = Tools.GLYPHS.FOLD_OPEN .. Tools.get_tool_icon(tool_name)
    local close_prefix = Tools.GLYPHS.FOLD_CLOSE .. Tools.get_tool_icon(tool_name)
    local indent_prefix = Tools.GLYPHS.INDENT .. Tools.get_tool_icon(tool_name)
    local out = {}
    for i, line in ipairs(lines_of(h)) do
        if
            vim.startswith(line, open_prefix)
            or vim.startswith(line, close_prefix)
            or vim.startswith(line, indent_prefix)
        then
            out[#out + 1] = i - 1
        end
    end
    return out
end

---@param h pi.ChatHistory
---@return integer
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
    pump(20)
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
    pump(20)
    return win
end

--- Live-event shaped tool result.
---@param s string
---@return table
local function txt(s)
    return { content = { { type = "text", text = s } } }
end

--- Inner rows of a collapsed run straight from the buffer.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return string[]
local function inner_rows(h, run)
    local summary_row = h:_run_summary_row(run)
    assert.is_truthy(summary_row, "run summary row present")
    local count = #(run.collapsed_inner_lines or {})
    return vim.api.nvim_buf_get_lines(h:buf(), summary_row + 1, summary_row + 1 + count, false)
end

--- One pinned failure row's exact text.
---@param icon string
---@param name string
---@param detail string
---@param message string
---@return string
local function failure_row(icon, name, detail, message)
    return Tools.GLYPHS.INDENT
        .. Config.options.labels.tool_failure
        .. " "
        .. icon
        .. " "
        .. name
        .. "  "
        .. detail
        .. " — "
        .. Tools.strip_failure_mark(message)
end

--- The 3-file / 2-directory fixture's expected ledger rows.
---@return string[]
local function expected_three_file_inner()
    return {
        Tools.GLYPHS.INDENT .. Tools.GLYPHS.FOLDER .. "src/",
        FILE_INDENT .. Tools.get_tool_icon("edit") .. " write, edit  utils/a.ts  +4",
        FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  utils/b.ts  +2 -1",
        FILE_INDENT .. Tools.get_tool_icon("write") .. " write  views/c.ts  +3 lines",
        "",
    }
end

describe("grouped render: per-file pinned ledger", function()
    local created
    local temp_dirs
    local base_wins
    local saved_files_max
    local saved_flush_ms

    before_each(function()
        created = {}
        temp_dirs = {}
        base_wins = vim.api.nvim_list_wins()
        saved_files_max = Config.options.assistant_files_max
        saved_flush_ms = History._stream_flush_ms
        History._stream_flush_ms = 1
        Config.options.render = { engine = "builtin" }
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        Config.options.assistant_render = "grouped"
        Config.options.assistant_files_max = 10
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    after_each(function()
        for _, h in ipairs(created) do
            local ok, win = pcall(function()
                return h:win()
            end)
            if ok and win and vim.api.nvim_win_is_valid(win) then
                pcall(vim.api.nvim_win_close, win, true)
            end
            pcall(function()
                h:clear()
            end)
            pcall(function()
                local buf = h:buf()
                if buf and vim.api.nvim_buf_is_valid(buf) then
                    vim.api.nvim_buf_delete(buf, { force = true })
                end
            end)
        end
        if #vim.api.nvim_list_tabpages() > 1 then
            pcall(vim.cmd, "tabonly")
        end
        for _, w in ipairs(vim.api.nvim_list_wins()) do
            if not vim.tbl_contains(base_wins, w) then
                pcall(vim.api.nvim_win_close, w, true)
            end
        end
        if #base_wins > 0 and vim.api.nvim_win_is_valid(base_wins[1]) then
            pcall(vim.api.nvim_set_current_win, base_wins[1])
        end
        for _, dir in ipairs(temp_dirs) do
            pcall(vim.fn.delete, dir, "rf")
        end
        History._stream_flush_ms = saved_flush_ms
        Config.options.assistant_files_max = saved_files_max
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    ---@param tab integer
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        created[#created + 1] = h
        return h
    end

    --- Canonical temp workspace; deleted in after_each.
    ---@return string
    local function make_temp_dir()
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        dir = vim.uv.fs_realpath(dir) or dir
        temp_dirs[#temp_dirs + 1] = dir
        return dir
    end

    --- Start the assistant turn and wait for its scheduled callback.
    ---@param h pi.ChatHistory
    local function start_run(h)
        h:on_agent_start(os.time())
        wait_for(function()
            return h._agent_start_time ~= nil
        end, "assistant turn start")
    end

    --- Add one edit call and wait for its start/end callbacks.
    ---@param h pi.ChatHistory
    ---@param id string
    ---@param path string
    ---@param old_text string
    ---@param new_text string
    ---@param result? string non-nil marks the call failed
    local function add_edit(h, id, path, old_text, new_text, result)
        h:on_tool_start("edit", id, { path = path, edits = { { oldText = old_text, newText = new_text } } })
        wait_for(function()
            local block = h._tool_blocks[id]
            return block ~= nil and block.run ~= nil
        end, "edit " .. id .. " started")
        h:on_tool_end("edit", id, txt(result or "ok"), result ~= nil)
        wait_for(function()
            local block = h._tool_blocks[id]
            return block ~= nil and block.finished == true
        end, "edit " .. id .. " finished")
    end

    --- Add one write call and wait for its start/end callbacks.
    ---@param h pi.ChatHistory
    ---@param id string
    ---@param path string
    ---@param content string
    ---@param result? string non-nil marks the call failed
    local function add_write(h, id, path, content, result)
        h:on_tool_start("write", id, { path = path, content = content })
        wait_for(function()
            local block = h._tool_blocks[id]
            return block ~= nil and block.run ~= nil
        end, "write " .. id .. " started")
        h:on_tool_end("write", id, txt(result or "ok"), result ~= nil)
        wait_for(function()
            local block = h._tool_blocks[id]
            return block ~= nil and block.finished == true
        end, "write " .. id .. " finished")
    end

    --- The 3-file / 2-directory fixture: a write+edit, an edit, and a write.
    ---@param h pi.ChatHistory
    ---@param root string
    local function build_three_files(h, root)
        add_write(h, "w-a", root .. "/src/utils/a.ts", "line1\nline2\nline3\n")
        add_edit(h, "e-a", "src/utils/a.ts", "line1", "line1\nline2")
        add_edit(h, "e-b", "src/utils/b.ts", "alpha\nbeta", "alpha\nBETA\ngamma")
        add_write(h, "w-c", "src/views/c.ts", "a\nb\nc\n")
    end

    it("renders a common-directory header and one relative row per changed file", function()
        local h = new_history(TAB)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        build_three_files(h, root)

        assert.are.equal(1, #h._runs, "one run")
        local run = h._runs[1]
        assert.is_true(run.hidden, "run is collapsed")
        local inner = inner_rows(h, run)
        assert.are.same(expected_three_file_inner(), inner)
        for _, line in ipairs(inner) do
            assert.is_nil(line:find(root, 1, true), "no absolute workspace path in a ledger row")
        end
        assert.are.equal(0, #header_rows(h, "edit"), "no edit block headers while collapsed")
        assert.are.equal(0, #header_rows(h, "write"), "no write block headers while collapsed")
    end)

    it("spans the verb/icon part with PiToolHeader and path+stat with PiToolCall", function()
        local h = new_history(TAB + 1)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        build_three_files(h, root)

        local file_row = rows_with(h, "utils/a.ts")[1]
        assert.is_truthy(file_row, "file row present")
        local line = lines_of(h)[file_row + 1]
        local marks = vim.api.nvim_buf_get_extmarks(h:buf(), NS, { file_row, 0 }, { file_row, -1 }, {
            details = true,
        })
        local header_mark, call_mark
        for _, mark in ipairs(marks) do
            local details = mark[4]
            if details.hl_group == "PiToolHeader" then
                header_mark = mark
            elseif details.hl_group == "PiToolCall" then
                call_mark = mark
            end
        end
        assert.is_truthy(header_mark, "PiToolHeader extmark on the file row")
        assert.is_truthy(call_mark, "PiToolCall extmark on the file row")

        local head = FILE_INDENT .. Tools.get_tool_icon("edit") .. " write, edit"
        assert.are.equal(file_row, header_mark[2])
        assert.are.equal(#FILE_INDENT, header_mark[3])
        assert.are.equal(#head, header_mark[4].end_col)
        assert.are.equal(
            Tools.get_tool_icon("edit") .. " write, edit",
            line:sub(header_mark[3] + 1, header_mark[4].end_col)
        )
        assert.are.equal(file_row, call_mark[2])
        assert.are.equal(#head, call_mark[3])
        assert.are.equal(#line, call_mark[4].end_col)
        assert.are.equal("  utils/a.ts  +4", line:sub(call_mark[3] + 1, call_mark[4].end_col))
    end)

    it("pins failures first and excludes them from the per-file sums", function()
        local h = new_history(TAB + 2)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        add_edit(h, "e-ok-a", "src/a.ts", "a", "b")
        add_edit(
            h,
            "e-fail-a",
            "src/a.ts",
            "keep1\nkeep2\nkeep3",
            "new1\nnew2\nnew3\nnew4",
            "rejected\n✗ oldText not found"
        )
        add_write(h, "w-fail", "src/fail.ts", "x\ny\nz\nw\n", "error: disk full")
        add_edit(h, "e-ok-b", "src/b.ts", "one\ntwo", "ONE\nTWO")

        local run = h._runs[1]
        assert.are.equal(2, run.failed, "both failed calls counted")
        local inner = inner_rows(h, run)
        assert.are.same({
            failure_row(Tools.get_tool_icon("edit"), "edit", "src/a.ts", "✗ oldText not found"),
            failure_row(Tools.get_tool_icon("write"), "write", "src/fail.ts", "error: disk full"),
            Tools.GLYPHS.INDENT .. Tools.GLYPHS.FOLDER .. "src/",
            FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  a.ts  +1 -1",
            FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  b.ts  +2 -2",
            "",
        }, inner)
        assert.are.equal(0, #rows_with(h, "fail.ts  +"), "the failed write created no file row")
    end)

    it("caps file rows at assistant_files_max and still lists every failure", function()
        Config.options.assistant_files_max = 3
        local h = new_history(TAB + 3)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        add_edit(h, "e-f1", "src/fail1.ts", "old", "new", "✗ oldText not found")
        add_write(h, "w-f2", "src/fail2.ts", "x\ny\n", "error: disk full")
        for i = 1, 6 do
            add_edit(h, "e-" .. i, "src/d" .. i .. "/file" .. i .. ".ts", "a", "b")
        end

        local run = h._runs[1]
        local expected = {
            failure_row(Tools.get_tool_icon("edit"), "edit", "src/fail1.ts", "✗ oldText not found"),
            failure_row(Tools.get_tool_icon("write"), "write", "src/fail2.ts", "error: disk full"),
            Tools.GLYPHS.INDENT .. Tools.GLYPHS.FOLDER .. "src/",
            FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  d1/file1.ts  +1 -1",
            FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  d2/file2.ts  +1 -1",
            FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  d3/file3.ts  +1 -1",
            Tools.GLYPHS.INDENT .. "⋯ +3 more files",
            "",
        }
        assert.are.same(expected, inner_rows(h, run))
        assert.are.equal(2, run.failed, "failures are never capped")
    end)

    it("lists every file and no cap row when assistant_files_max = 0", function()
        Config.options.assistant_files_max = 0
        local h = new_history(TAB + 4)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        for i = 1, 6 do
            add_edit(h, "e-" .. i, "src/d" .. i .. "/file" .. i .. ".ts", "a", "b")
        end

        local run = h._runs[1]
        local expected = {
            Tools.GLYPHS.INDENT .. Tools.GLYPHS.FOLDER .. "src/",
        }
        for i = 1, 6 do
            expected[#expected + 1] = FILE_INDENT
                .. Tools.get_tool_icon("edit")
                .. " edit  d"
                .. i
                .. "/file"
                .. i
                .. ".ts  +1 -1"
        end
        expected[#expected + 1] = ""
        assert.are.same(expected, inner_rows(h, run))
        assert.are.equal(0, #rows_with(h, "more files"), "no cap row when unlimited")
    end)

    it("expands from a file row and collapses from the summary byte-identically", function()
        local h = new_history(TAB + 5)
        local win = open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        build_three_files(h, root)

        local run = h._runs[1]
        local collapsed = lines_of(h)
        local file_row = rows_with(h, "utils/a.ts")[1]
        assert.is_truthy(file_row, "file row present")
        vim.api.nvim_win_set_cursor(win, { file_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "<Tab> on a file row expands the run")
        assert.is_false(run.hidden, "run is visible after the toggle")
        assert.is_true(#lines_of(h) > #collapsed, "expanded view shows member blocks")
        assert.are.equal(2, #header_rows(h, "edit"), "both edit member headers restored")
        assert.are.equal(2, #header_rows(h, "write"), "both write member headers restored")

        local summary_row = h:_run_summary_row(run)
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "<Tab> on the summary collapses again")
        assert.are.same(collapsed, lines_of(h), "collapse roundtrip is byte-identical")

        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "<Tab> on the summary still expands")
        assert.is_false(run.hidden, "summary row expands the run")
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "<Tab> on the summary collapses")
        assert.are.same(collapsed, lines_of(h), "second roundtrip is byte-identical")
    end)

    it("resolves a file row with gf and is a no-op on header, cap and failure rows", function()
        Config.options.assistant_files_max = 2
        local root = make_temp_dir()
        vim.fn.mkdir(root .. "/src", "p")
        for _, name in ipairs({ "a.ts", "b.ts", "c.ts", "fail.ts" }) do
            vim.fn.writefile({ "local x = 1" }, root .. "/src/" .. name)
        end

        local h = new_history(TAB + 6)
        local win = open_window(h)
        h:set_cwd(root)
        start_run(h)
        add_edit(h, "e-fail", "src/fail.ts", "old", "new", "✗ oldText not found")
        add_edit(h, "e-a", "src/a.ts", "a", "b")
        add_edit(h, "e-b", "src/b.ts", "a", "b")
        add_edit(h, "e-c", "src/c.ts", "a", "b")

        local run = h._runs[1]
        local summary_row = h:_run_summary_row(run)
        assert.is_truthy(summary_row, "summary row present")
        -- Inner offsets: 0 failure, 1 header, 2 file a, 3 file b, 4 cap, 5 blank.
        local failure_row_idx = summary_row + 1
        local header_row_idx = summary_row + 2
        local file_row_idx = summary_row + 3
        local cap_row_idx = summary_row + 5
        local lines = lines_of(h)
        assert.is_truthy(lines[failure_row_idx + 1]:find("fail.ts", 1, true), "failure row first")
        assert.is_truthy(lines[header_row_idx + 1]:find(Tools.GLYPHS.FOLDER, 1, true), "header row second")
        assert.is_truthy(lines[file_row_idx + 1]:find("a.ts  +1 -1", 1, true), "file row third")
        assert.is_truthy(lines[cap_row_idx + 1]:find("more files", 1, true), "cap row present")

        local function goto_row(row)
            vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
            return h:goto_path_at_cursor()
        end

        assert.is_true(goto_row(file_row_idx), "gf on a file row resolves the file")
        local opened = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
        assert.are.equal(vim.uv.fs_realpath(root .. "/src/a.ts"), vim.uv.fs_realpath(opened), "opens the real file")
        assert.is_false(goto_row(header_row_idx), "gf on the prefix header row is a no-op")
        assert.is_false(goto_row(cap_row_idx), "gf on the cap row is a no-op")
        assert.is_false(goto_row(failure_row_idx), "gf on a failure row is a no-op")
    end)

    it("copies the member source text, never the ledger rows", function()
        local h = new_history(TAB + 7)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        build_three_files(h, root)

        local run = h._runs[1]
        local summary_row = h:_run_summary_row(run)
        local file_row = rows_with(h, "utils/a.ts")[1]
        assert.is_truthy(file_row and summary_row, "summary and file row present")

        local target = h:copy_target_at(file_row)
        assert.is_truthy(target, "file row has a copy target")
        assert.are.equal("run", target.kind, "copy target is the whole run")
        assert.is_truthy(target.text:find("2 + line2", 1, true), "member edit source is part of the copy")
        assert.is_truthy(target.text:find("- beta", 1, true), "member diff lines are part of the copy")
        assert.is_nil(target.text:find("write, edit", 1, true), "ledger verbs are not the copy source")
        assert.is_nil(target.text:find(Tools.GLYPHS.FOLDER, 1, true), "ledger header is not the copy source")
        assert.are_not.equal(lines_of(h)[file_row + 1], target.text, "the ledger row text is not copied")

        local direct = h:_run_target_at(file_row)
        assert.is_truthy(direct, "internal target lookup succeeds")
        assert.are.equal("run", direct.kind)
        assert.are.equal(target.text, direct.text)
    end)

    it("follows the bottom as eight distinct-file pinned rows grow live", function()
        local h = new_history(TAB + 8)
        local win = open_small_window(h)
        h:add_user_message("Update eight files.", os.time() * 1000, 0, nil)
        pump(20)
        h:on_agent_start(nil)
        wait_for(function()
            return h._agent_start_time ~= nil
        end, "assistant turn start")
        for i = 1, 8 do
            local id = "live-edit-" .. i
            h:on_tool_start("edit", id, {
                path = "src/file" .. i .. ".ts",
                edits = { { oldText = "a", newText = "b" } },
            })
            wait_for(function()
                local block = h._tool_blocks[id]
                return block ~= nil and block.run ~= nil
            end, "live edit " .. i .. " started")
            h:on_tool_end("edit", id, txt("Successfully replaced 1 block"), false)
            wait_for(function()
                local block = h._tool_blocks[id]
                return block ~= nil and block.finished == true
            end, "live edit " .. i .. " finished")
            pump(30)
        end

        local total = vim.api.nvim_buf_line_count(h:buf())
        local last_visible = vim.api.nvim_win_call(win, function()
            return vim.fn.line("w$")
        end)
        local cursor_line = vim.api.nvim_win_get_cursor(win)[1]
        assert.are.equal(total, last_visible, "the live window follows the growing pinned rows")
        assert.are.equal(total, cursor_line, "the cursor stays parked on the last line")
        assert.is_true(h._auto_follow, "follow stays enabled")
        assert.are.equal(8, #rows_with(h, "  +1 -1"), "eight distinct file rows are pinned")

        h:on_agent_end("Completed", nil)
        pump(60)
    end)

    it("maps pinned_paths to file-row inner offsets only", function()
        Config.options.assistant_files_max = 2
        local h = new_history(TAB + 9)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        start_run(h)
        add_edit(h, "e-fail", "src/fail.ts", "old", "new", "✗ oldText not found")
        add_edit(h, "e-a", "src/a.ts", "a", "b")
        add_edit(h, "e-b", "src/b.ts", "a", "b")
        add_edit(h, "e-c", "src/c.ts", "a", "b")

        local run = h._runs[1]
        local paths = run.pinned_paths
        assert.is_truthy(paths, "pinned path map present")
        -- Inner offsets: 0 failure, 1 header, 2 file a, 3 file b, 4 cap, 5 blank.
        assert.is_nil(paths[0], "no entry for the failure row")
        assert.is_nil(paths[1], "no entry for the prefix header row")
        assert.are.equal(root .. "/src/a.ts", paths[2], "first file row maps to its absolute path")
        assert.are.equal(root .. "/src/b.ts", paths[3], "second file row maps to its absolute path")
        assert.is_nil(paths[4], "no entry for the cap row")
        assert.is_nil(paths[5], "no entry for the trailing blank row")
        local count = 0
        for _ in pairs(paths) do
            count = count + 1
        end
        assert.are.equal(2, count, "only rendered file rows are mapped")
    end)

    it("replays the same ledger deterministically with a frozen duration token", function()
        local h = new_history(TAB + 10)
        open_window(h)
        local root = make_temp_dir()
        h:set_cwd(root)
        h._replaying = true
        h:add_user_message("Update three files.", BASE - 5000, 0, nil)
        h:on_agent_start(BASE)
        h:on_tool_start(
            "write",
            "w-a",
            { path = "src/utils/a.ts", content = "line1\nline2\nline3\n" },
            { replay = true, started_at = BASE }
        )
        h:on_tool_end("write", "w-a", txt("ok"), false, { replay = true, ended_at = BASE + 4000 })
        h:on_tool_start(
            "edit",
            "e-a",
            { path = "src/utils/a.ts", edits = { { oldText = "line1", newText = "line1\nline2" } } },
            { replay = true, started_at = BASE }
        )
        h:on_tool_end("edit", "e-a", txt("ok"), false, { replay = true, ended_at = BASE + 8000 })
        h:on_tool_start(
            "edit",
            "e-b",
            { path = "src/utils/b.ts", edits = { { oldText = "alpha\nbeta", newText = "alpha\nBETA\ngamma" } } },
            { replay = true, started_at = BASE }
        )
        h:on_tool_end("edit", "e-b", txt("ok"), false, { replay = true, ended_at = BASE + 10000 })
        h:on_tool_start(
            "write",
            "w-c",
            { path = "src/views/c.ts", content = "a\nb\nc\n" },
            { replay = true, started_at = BASE }
        )
        h:on_tool_end("write", "w-c", txt("ok"), false, { replay = true, ended_at = BASE + 12000 })
        h:on_agent_end()
        h._replaying = false

        wait_for(function()
            local run = h._runs[1]
            return run ~= nil
                and run.sealed == true
                and #h._runs == 1
                and run.members[4] ~= nil
                and run.members[4].finished == true
        end, "replayed run sealed")
        pump(40)

        local run = h._runs[1]
        assert.is_true(run.replay, "run is a replay")
        assert.are.equal(12000, run.elapsed_ms, "duration derives from replay timestamps")
        local summary_row = h:_run_summary_row(run)
        assert.is_truthy(summary_row, "summary row present")
        assert.are.equal(
            Tools.GLYPHS.FOLD_CLOSE .. "2 writes, 2 edits · 12s",
            lines_of(h)[summary_row + 1],
            "replayed summary freezes the derived duration"
        )
        assert.are.same(expected_three_file_inner(), inner_rows(h, run))
    end)
end)
