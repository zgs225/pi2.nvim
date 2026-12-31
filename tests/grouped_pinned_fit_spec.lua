-- Grouped (quiet) render: the collapsed pinned-row width fitter, failure-row
-- grammar/highlights, expanded grouped failure footer, and resize/set_win refit.
--
-- Drives the real History module and real float window widths. Every pinned row
-- (failure rows, the directory header, file rows and the `⋯ +N more files` cap
-- row) must stay on one line within `max(20, history-width - 1)` display
-- columns; failure fitting prioritizes the reason, elides/drops the detail, and
-- never double-elides; ledger rows keep their head/stat and the real path map;
-- the expanded grouped failure footer carries the stripped reason; and resize
-- or `set_win` refits collapsed rows without toggling or losing gf/copy state.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")
local Path = require("pi.path")

local TAB = 2310
local NS = vim.api.nvim_create_namespace("pi-chat")
local INV = vim.api.nvim_get_namespaces()["pi-chat"] or NS
local INDENT = Tools.GLYPHS.INDENT
local FILE_INDENT = Tools.GLYPHS.INDENT .. "  "

---@param ms integer?
local function pump(ms)
    vim.wait(ms or 20, function()
        return false
    end)
end

---@param pred fun(): boolean
---@param what string
local function wait_for(pred, what)
    assert.is_true(vim.wait(10000, pred, 5), "timed out waiting for " .. what)
    pump(20)
end

---@param width integer
---@return integer
local function budget_of(width)
    return math.max(20, width - 1)
end

---@param h pi.ChatHistory
---@return string[]
local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

---@param h pi.ChatHistory
---@param row integer 0-indexed
---@return string
local function line_at(h, row)
    return vim.api.nvim_buf_get_lines(h:buf(), row, row + 1, false)[1] or ""
end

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

---@param s string
---@return table
local function txt(s)
    return { content = { { type = "text", text = s } } }
end

---@param h pi.ChatHistory
---@param width integer
---@return integer
local function open_window(h, width)
    local win = vim.api.nvim_open_win(h:buf(), false, {
        relative = "editor",
        row = 1,
        col = 1,
        width = width,
        height = 40,
        style = "minimal",
    })
    h:set_win(win)
    pump(60)
    return win
end

---@param win integer
---@param width integer
local function resize_window(win, width)
    vim.api.nvim_win_set_config(win, { relative = "editor", row = 1, col = 1, width = width, height = 40 })
    vim.api.nvim_exec_autocmds("WinResized", {})
end

--- All extmarks on `row` reduced to plain spans.
---@param h pi.ChatHistory
---@param row integer
---@return { col: integer, end_col: integer, hl: string?, line_hl: string? }[]
local function marks_on(h, row)
    local out = {}
    local marks = vim.api.nvim_buf_get_extmarks(h:buf(), INV, { row, 0 }, { row, -1 }, { details = true })
    for _, mark in ipairs(marks) do
        local d = mark[4] or {}
        out[#out + 1] = {
            col = mark[3],
            end_col = d.end_col or mark[3],
            hl = d.hl_group,
            line_hl = d.line_hl_group,
        }
    end
    return out
end

--- Whether any mark carrying `hl` covers the byte range [from, to).
---@param marks { col: integer, end_col: integer, hl: string? }[]
---@param from integer
---@param to integer
---@param hl string
---@return boolean
local function covered_by(marks, from, to, hl)
    for col = from, to - 1 do
        local ok = false
        for _, mark in ipairs(marks) do
            if mark.hl == hl and mark.col <= col and col < mark.end_col then
                ok = true
                break
            end
        end
        if not ok then
            return false
        end
    end
    return true
end

--- Assert no mark of `hl` reaches beyond `limit_col` (0-based byte offset).
---@param marks { col: integer, end_col: integer, hl: string? }[]
---@param hl string
---@param limit_col integer
---@param what string
local function assert_hl_within(marks, hl, limit_col, what)
    for _, mark in ipairs(marks) do
        if mark.hl == hl then
            assert.is_true(
                mark.end_col <= limit_col,
                what .. ": " .. hl .. " extends to " .. mark.end_col .. " > " .. limit_col
            )
        end
    end
end

--- 0-based byte offsets that are UTF-8 character boundaries of `s`.
---@param s string
---@return table<integer, boolean>
local function utf8_boundaries(s)
    local starts = { [0] = true }
    local i = 1
    while i <= #s do
        local b = s:byte(i)
        local n
        if b < 0x80 then
            n = 1
        elseif b >= 0xC2 and b <= 0xDF then
            n = 2
        elseif b >= 0xE0 and b <= 0xEF then
            n = 3
        elseif b >= 0xF0 and b <= 0xF4 then
            n = 4
        else
            error(("invalid UTF-8 lead byte 0x%02x at %d"):format(b, i))
        end
        assert.is_true(i + n - 1 <= #s, "truncated UTF-8 sequence")
        for k = 1, n - 1 do
            local c = s:byte(i + k)
            assert.is_true(c ~= nil and c >= 0x80 and c <= 0xBF, "invalid UTF-8 continuation byte")
        end
        i = i + n
        starts[i - 1] = true
    end
    assert.are.equal(#s + 1, i, "UTF-8 decode did not end exactly at end of string")
    return starts
end

---@param line string
local function assert_valid_utf8(line)
    assert.is_nil(line:find("\239\191\189", 1, true), "replacement character in rendered row")
    utf8_boundaries(line)
end

---@param line string
---@param width integer
---@param what string
local function assert_fits(line, width, what)
    assert.is_nil(line:find("\n", 1, true), what .. ": row must be a single line")
    local w = vim.fn.strdisplaywidth(line)
    assert.is_true(
        w <= budget_of(width),
        ("%s: display width %d exceeds budget %d at window %d: %s"):format(what, w, budget_of(width), width, line)
    )
end

--- Non-empty inner rows (buffer text) of a collapsed run.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return string[]
---@return integer summary_row
local function pinned_rows(h, run)
    local summary_row = h:_run_summary_row(run)
    assert.is_truthy(summary_row, "run summary row present")
    local count = #(run.collapsed_inner_lines or {})
    local raw = vim.api.nvim_buf_get_lines(h:buf(), summary_row + 1, summary_row + 1 + count, false)
    local out = {}
    for _, line in ipairs(raw) do
        if line ~= "" then
            out[#out + 1] = line
        end
    end
    return out, summary_row
end

--- Split a failure row into its detail/reason pieces (nil detail when absent).
---@param line string
---@return string prefix
---@return string? detail
---@return string reason
local function split_failure(line)
    local sep_start, sep_end = line:find(" — ", 1, true)
    assert.is_truthy(sep_start, "failure row has a ` — ` separator: " .. line)
    local before = line:sub(1, sep_start - 1)
    -- The first double-space after the two-space indent is the detail gap; the
    -- fixed prefix itself has only single spaces between label/icon/name.
    local gap = before:find("  ", 3, true)
    local prefix, detail
    if gap then
        prefix = before:sub(1, gap - 1)
        detail = before:sub(gap + 2)
    else
        prefix = before
        detail = nil
    end
    local reason = line:sub(sep_end + 1)
    return prefix, detail, reason
end

--- Build one failed bash call in the current run.
---@param h pi.ChatHistory
---@param id string
---@param command string
---@param output string
local function add_failed_bash(h, id, command, output)
    h:on_tool_start("bash", id, { command = command })
    wait_for(function()
        local block = h._tool_blocks[id]
        return block ~= nil and block.run ~= nil
    end, "bash " .. id .. " started")
    h:on_tool_end("bash", id, txt(output), true)
    wait_for(function()
        local block = h._tool_blocks[id]
        return block ~= nil and block.finished == true
    end, "bash " .. id .. " finished")
    pump(30)
end

---@param h pi.ChatHistory
---@param id string
---@param path string
---@param old_text string
---@param new_text string
---@param failed_result? string
local function add_edit(h, id, path, old_text, new_text, failed_result)
    h:on_tool_start("edit", id, { path = path, edits = { { oldText = old_text, newText = new_text } } })
    wait_for(function()
        local block = h._tool_blocks[id]
        return block ~= nil and block.run ~= nil
    end, "edit " .. id .. " started")
    h:on_tool_end("edit", id, txt(failed_result or "ok"), failed_result ~= nil)
    wait_for(function()
        local block = h._tool_blocks[id]
        return block ~= nil and block.finished == true
    end, "edit " .. id .. " finished")
    pump(30)
end

---@param h pi.ChatHistory
---@param id string
---@param path string
---@param content string
local function add_write(h, id, path, content)
    h:on_tool_start("write", id, { path = path, content = content })
    wait_for(function()
        local block = h._tool_blocks[id]
        return block ~= nil and block.run ~= nil
    end, "write " .. id .. " started")
    h:on_tool_end("write", id, txt("ok"), false)
    wait_for(function()
        local block = h._tool_blocks[id]
        return block ~= nil and block.finished == true
    end, "write " .. id .. " finished")
    pump(30)
end

---@param h pi.ChatHistory
local function start_run(h)
    h:on_agent_start(os.time())
    wait_for(function()
        return h._agent_start_time ~= nil
    end, "assistant turn start")
end

describe("grouped pinned-row width fitter", function()
    local created
    local temp_dirs
    local base_wins
    local base_tabs
    local saved_files_max
    local saved_flush_ms
    local saved_columns

    before_each(function()
        created = {}
        temp_dirs = {}
        base_wins = vim.api.nvim_list_wins()
        base_tabs = vim.api.nvim_list_tabpages()
        saved_files_max = Config.options.assistant_files_max
        saved_flush_ms = History._stream_flush_ms
        saved_columns = vim.o.columns
        -- Headless Neovim defaults to 80 columns and clamps wider floats; these
        -- specs drive real 100-column windows too.
        vim.o.columns = 200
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
        for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
            if tab ~= base_tabs[1] and vim.api.nvim_tabpage_is_valid(tab) then
                pcall(vim.api.nvim_set_current_tabpage, tab)
                pcall(vim.cmd, "tabclose")
            end
        end
        if base_tabs[1] and vim.api.nvim_tabpage_is_valid(base_tabs[1]) then
            pcall(vim.api.nvim_set_current_tabpage, base_tabs[1])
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
        pcall(function()
            vim.o.columns = saved_columns
        end)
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

    ---@return string
    local function make_temp_dir()
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        dir = vim.uv.fs_realpath(dir) or dir
        temp_dirs[#temp_dirs + 1] = dir
        return dir
    end

    ---@param dir string
    ---@param rel string
    ---@param content string
    local function write_file(dir, rel, content)
        local path = dir .. "/" .. rel
        vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
        vim.fn.writefile(vim.split(content, "\n", { plain = true }), path)
    end

    ---@param h pi.ChatHistory
    ---@param row integer
    ---@return boolean
    local function goto_row(h, win, row)
        vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
        return h:goto_path_at_cursor()
    end

    it("segments a collapsed failure row and strips a duplicate failure mark", function()
        local h = new_history(TAB)
        local win = open_window(h, 100)
        local FAIL = Config.options.labels.tool_failure
        local icon = Tools.get_tool_icon("bash")
        local cmd = "bun test tests/auth_spec.lua"
        local reason = "rejects an expired token"
        local detail = cmd

        start_run(h)
        add_failed_bash(h, "b1", cmd, "banner\n✗ " .. reason .. "\nmore")

        local run = h._runs[1]
        assert.is_true(run.hidden, "run is collapsed")
        local inner, summary_row = pinned_rows(h, run)
        assert.are.equal(1, #inner, "one failure row")
        local line = inner[1]
        local expected = INDENT .. FAIL .. " " .. icon .. " bash  " .. detail .. " — " .. reason
        assert.are.equal(expected, line, "grammar strips the duplicate failure mark")
        assert.is_nil(line:find("✗", 1, true), "no duplicate mark remains")

        local row = summary_row + 1
        local marks = marks_on(h, row)
        local label_start = #INDENT
        local label_end = label_start + #FAIL
        local head_start = label_end + 1
        local head_end = #(INDENT .. FAIL .. " " .. icon .. " bash")
        local sep_start = line:find(" — ", 1, true) - 1
        local sep_end = sep_start + #" — "
        local detail_start = line:find(detail, 1, true) - 1
        local reason_start = line:find(reason, 1, true) - 1

        assert.is_true(covered_by(marks, label_start, label_end, "PiToolError"), "failure glyph PiToolError")
        assert.is_true(covered_by(marks, head_start, head_end, "PiToolHeader"), "icon+name PiToolHeader")
        assert.is_true(covered_by(marks, sep_start, sep_end, "PiToolStatus"), "separator PiToolStatus")
        assert.is_true(covered_by(marks, detail_start, detail_start + #detail, "PiToolCall"), "detail PiToolCall")
        assert.is_true(covered_by(marks, reason_start, #line, "PiToolCall"), "reason PiToolCall")

        -- No whole-row PiToolError: the error highlight stops at the failure glyph.
        assert_hl_within(marks, "PiToolError", label_end, "failure row")
        for _, mark in ipairs(marks) do
            assert.is_false(
                mark.hl == "PiToolError" and mark.col == 0 and mark.end_col == #line,
                "failure row must not be painted whole-row PiToolError"
            )
        end
        assert.is_true(win > 0)
    end)

    it(
        "fits a long bash failure at 100/60/40/30, prioritizing the reason and dropping the detail at narrow widths",
        function()
            local FAIL = Config.options.labels.tool_failure
            local icon = Tools.get_tool_icon("bash")
            local prefix = INDENT .. FAIL .. " " .. icon .. " bash"
            local long_cmd = "bun test " .. string.rep("feature/", 12) .. "expired_token_spec.lua"
            local long_reason = "error: " .. string.rep("expected token rejection ", 12) .. "tail-marker"
            local widths = { 100, 60, 40, 30 }
            local reason_widths = {}
            local details = {}

            for i, width in ipairs(widths) do
                local h = new_history(TAB + i)
                open_window(h, width)
                start_run(h)
                add_failed_bash(h, "b" .. i, long_cmd, "banner\n" .. long_reason .. "\nmore")

                local run = h._runs[1]
                local inner = pinned_rows(h, run)
                assert.are.equal(1, #inner, "one failure row at width " .. width)
                local line = inner[1]
                assert_fits(line, width, "long bash failure")
                assert.is_true(vim.startswith(line, prefix), "prefix fixed")
                local row_prefix, detail, reason = split_failure(line)
                assert.are.equal(prefix, row_prefix, "failure line prefix is intact")
                assert.is_not_nil(reason)
                assert.is_true(#reason > 0, "reason present")
                assert.is_nil(reason:find("……", 1, true), "no double ellipsis in reason")
                local ellipses = 0
                for _ in reason:gmatch("…") do
                    ellipses = ellipses + 1
                end
                assert.is_true(ellipses <= 1, "at most one ellipsis in the reason")
                assert.is_truthy(reason:match("^err"), "reason head preserved")
                assert.is_truthy(reason:find("…", 1, true), "long reason is middle-elided")
                assert.is_true(#reason < #long_reason, "elided reason is shorter than the raw line")
                reason_widths[width] = vim.fn.strdisplaywidth(reason)
                details[width] = detail ~= nil

                if width == 100 then
                    assert.is_truthy(detail, "roomy row retains a detail share")
                    assert.is_truthy(detail:find("…", 1, true), "long detail is middle-elided")
                    assert.is_true(vim.fn.strdisplaywidth(detail) >= 16, "detail share is at least MIN_DETAIL")
                    assert.is_true(vim.fn.strdisplaywidth(detail) < #long_cmd, "detail was truncated")
                else
                    assert.is_nil(detail, "narrow row drops the detail below its share at width " .. width)
                    assert.is_nil(line:find("bun test", 1, true), "no command detail at width " .. width)
                end
            end

            assert.is_true(reason_widths[100] > reason_widths[60], "reason grows with available width 60→100")
            assert.is_true(reason_widths[60] > reason_widths[40], "reason grows with available width 40→60")
            assert.is_true(reason_widths[40] > reason_widths[30], "reason grows with available width 30→40")
            assert.is_true(details[100], "default threshold split keeps detail at 100")
            assert.is_false(details[60], "detail dropped at 60 for a 120-col reason")
        end
    )

    it("keeps both parts when they fit, prioritizes a short reason, and drops a detail below 16 cells", function()
        local FAIL = Config.options.labels.tool_failure
        local icon = Tools.get_tool_icon("bash")
        local prefix = INDENT .. FAIL .. " " .. icon .. " bash"

        -- Roomy: both short parts fit untouched.
        do
            local h = new_history(TAB + 10)
            open_window(h, 60)
            start_run(h)
            add_failed_bash(h, "short", "make test", "error: boom")
            local inner = pinned_rows(h, h._runs[1])
            local expected = prefix .. "  make test — error: boom"
            assert.are.equal(expected, inner[1], "short detail+reason fit with no ellipsis")
            assert_fits(inner[1], 60, "short failure")
        end

        -- Short reason + long detail: reason stays whole, detail takes the rest.
        do
            local h = new_history(TAB + 11)
            open_window(h, 60)
            start_run(h)
            local cmd = "bun test " .. string.rep("some/deep/path/", 12) .. "auth_spec.lua"
            add_failed_bash(h, "long-detail", cmd, "error: boom")
            local inner = pinned_rows(h, h._runs[1])
            local line = inner[1]
            assert_fits(line, 60, "short reason + long detail")
            local row_prefix, detail, reason = split_failure(line)
            assert.are.equal(prefix, row_prefix)
            assert.are.equal("error: boom", reason, "short reason is never truncated for detail")
            assert.is_truthy(detail, "detail is retained when the reason leaves room")
            assert.is_truthy(detail:find("…", 1, true), "long detail is elided, not dropped")
            assert.is_true(vim.fn.strdisplaywidth(detail) >= 16, "detail gets at least MIN_DETAIL")
        end

        -- Narrow: the detail's 30% share is below 16 → drop it even with a short reason.
        do
            local h = new_history(TAB + 12)
            open_window(h, 30)
            start_run(h)
            local cmd = "bun test " .. string.rep("some/deep/path/", 12) .. "auth_spec.lua"
            add_failed_bash(h, "narrow-short", cmd, "error: boom")
            local inner = pinned_rows(h, h._runs[1])
            local line = inner[1]
            assert_fits(line, 30, "short reason narrow")
            local row_prefix, detail, reason = split_failure(line)
            assert.are.equal(prefix, row_prefix)
            assert.is_nil(detail, "detail dropped when its share is below MIN_DETAIL")
            assert.are.equal("error: boom", reason, "short reason stays intact")
        end
    end)

    it("shortens a deep edit failure path against the session cwd and drops it at width 40", function()
        local FAIL = Config.options.labels.tool_failure
        local icon = Tools.get_tool_icon("edit")
        local prefix = INDENT .. FAIL .. " " .. icon .. " edit"
        local root = make_temp_dir()
        local rel = "apps/web-antd/src/views/intelligent-qa/utils/qa-tool-renderers/deep/nested/component/TargetFile.ts"
        local abs = root .. "/" .. rel
        write_file(root, rel, "one\ntwo\n")

        for i, width in ipairs({ 100, 60, 40 }) do
            local h = new_history(TAB + 20 + i)
            open_window(h, width)
            h:set_cwd(root)
            start_run(h)
            add_edit(h, "e" .. i, abs, "one", "two", "✗ oldText not found")

            local run = h._runs[1]
            local inner = pinned_rows(h, run)
            assert.are.equal(1, #inner, "one failure row at width " .. width)
            local line = inner[1]
            assert_fits(line, width, "edit failure")
            assert.is_nil(line:find(root, 1, true), "no absolute workspace path in the detail")
            local row_prefix, detail, reason = split_failure(line)
            assert.are.equal(prefix, row_prefix)
            assert.are.equal("oldText not found", reason, "stripped duplicate mark")
            if width == 100 or width == 60 then
                assert.is_truthy(detail, "edit detail retained at width " .. width)
                assert.is_truthy(detail:find("TargetFile.ts", 1, true), "filename tail preserved")
                assert.is_truthy(detail:find("…", 1, true), "long relative path is middle-elided")
            else
                assert.is_nil(detail, "width 40 drops the edit detail")
                assert.is_nil(line:find("TargetFile.ts", 1, true), "no detail path at width 40")
            end
        end
    end)

    it("fits a wide-character (CJK) command and error without breaking UTF-8 or extmarks", function()
        local FAIL = Config.options.labels.tool_failure
        local icon = Tools.get_tool_icon("bash")
        local prefix = INDENT .. FAIL .. " " .. icon .. " bash"
        local cjk_cmd = "grep -n " .. string.rep("测试路径/", 15) .. "目标文件.lua"
        local cjk_reason = "error: " .. string.rep("失败原因很长的错误信息", 8) .. "结尾"

        for i, width in ipairs({ 100, 40 }) do
            local h = new_history(TAB + 30 + i)
            open_window(h, width)
            start_run(h)
            add_failed_bash(h, "cjk" .. i, cjk_cmd, cjk_reason)

            local run = h._runs[1]
            local inner, summary_row = pinned_rows(h, run)
            local line = inner[1]
            assert_fits(line, width, "CJK failure")
            assert_valid_utf8(line)
            local row_prefix, detail, reason = split_failure(line)
            assert.are.equal(prefix, row_prefix)
            assert_valid_utf8(reason)
            assert.is_nil(reason:find("……", 1, true), "no double ellipsis in CJK reason")
            if width == 100 then
                assert.is_truthy(reason:find("失败原因", 1, true), "CJK reason head survives")
                assert.is_truthy(detail, "CJK detail retained at 100")
                assert_valid_utf8(detail)
                assert.is_truthy(detail:find("grep %-n", 1), "CJK detail keeps its ASCII head token")
                assert.is_truthy(detail:find("…", 1, true), "CJK detail is middle-elided")
                assert.is_truthy(line:find("%.lua", 1), "CJK command filename tail survives")
            else
                assert.is_truthy(reason:find("失", 1, true), "CJK reason keeps a valid head")
                assert.is_nil(detail, "CJK detail dropped at 40")
            end

            -- Every extmark offset on the row must be a UTF-8 character boundary.
            local starts = utf8_boundaries(line)
            local marks = marks_on(h, summary_row + 1)
            for _, mark in ipairs(marks) do
                assert.is_true(starts[mark.col], "extmark col is a UTF-8 boundary")
                assert.is_true(starts[mark.end_col], "extmark end_col is a UTF-8 boundary")
                assert.is_true(mark.end_col <= #line, "extmark end_col within the line")
                if mark.hl == "PiToolError" then
                    assert.are.equal(FAIL, line:sub(mark.col + 1, mark.end_col), "error span is the failure glyph")
                end
            end
        end
    end)

    it("fits multiple failures (2 bash + 1 edit) at width 60 in emission order", function()
        local FAIL = Config.options.labels.tool_failure
        local root = make_temp_dir()
        local deep = root
            .. "/apps/web-antd/src/views/intelligent-qa/utils/qa-tool-renderers/component/DeeplyNamedFile.ts"
        write_file(root, deep:sub(#root + 2), "x\n")

        local h = new_history(TAB + 40)
        open_window(h, 60)
        h:set_cwd(root)
        start_run(h)
        local long_cmd = "bun test " .. string.rep("feature/", 12) .. "spec.lua"
        local long_reason = "error: " .. string.rep("expected value ", 16) .. "tail"
        add_failed_bash(h, "f1", long_cmd, long_reason)
        add_failed_bash(h, "f2", "cmd-two", "✗ second assert failed")
        add_edit(h, "f3", deep, "old", "new", "✗ oldText not found")

        local run = h._runs[1]
        assert.are.equal(3, run.failed, "all three failures counted")
        local inner = pinned_rows(h, run)
        assert.are.equal(3, #inner, "three failure rows and no ledger rows")
        for idx, line in ipairs(inner) do
            assert_fits(line, 60, "multi-failure row " .. idx)
            assert.is_true(
                vim.startswith(line, INDENT .. FAIL .. " "),
                "failure row " .. idx .. " uses the failure grammar"
            )
        end
        assert.is_truthy(inner[1]:find("bash", 1, true), "first row is bash")
        assert.is_truthy(inner[2]:find("bash", 1, true), "second row is bash")
        assert.is_truthy(inner[3]:find("edit", 1, true), "third row is edit")
        local _, _, r2 = split_failure(inner[2])
        assert.are.equal("second assert failed", r2, "stripped mark on second failure")
        local _, _, r3 = split_failure(inner[3])
        assert.are.equal("oldText not found", r3, "stripped mark on edit failure")
        assert.is_nil(inner[1]:find("✗", 1, true), "no duplicate mark on first failure")
        assert.is_nil(table.concat(inner, "\n"):find("more files", 1, true), "no cap row without ledger")
    end)

    it("fits the per-file ledger (header, file rows, cap row) at 100/60/40 and keeps gf/pinned_paths", function()
        Config.options.assistant_files_max = 3
        local root = make_temp_dir()
        local common = "apps/web-antd/src/views/intelligent-qa/utils/qa-tool-renderers"
        local files = {
            {
                rel = common .. "/descriptors/a-very-long-directory-name/location-view-renderer.ts",
                kind = "edit",
                old = "alpha\nbeta",
                new = "alpha\nBETA\ngamma",
                stat = "+2 -1",
                content = "alpha\nbeta\n",
            },
            {
                rel = common .. "/types.ts",
                kind = "edit",
                old = "a",
                new = "a\nb\nc\nd\ne",
                stat = "+4",
                content = "a\n",
            },
            {
                rel = common .. "/phase.ts",
                kind = "write",
                content_in = "1\n2\n3\n",
                stat = "+3 lines",
                content = "1\n2\n3\n",
            },
            { rel = common .. "/extra.ts", kind = "edit", old = "p", new = "p\nq", stat = "+1", content = "p\n" },
        }
        for _, f in ipairs(files) do
            write_file(root, f.rel, f.content)
        end
        local FAIL = Config.options.labels.tool_failure

        for i, width in ipairs({ 100, 60, 40 }) do
            local h = new_history(TAB + 50 + i)
            local win = open_window(h, width)
            h:set_cwd(root)
            start_run(h)
            add_failed_bash(h, "fail" .. i, "failing", "boom")
            for j, f in ipairs(files) do
                local id = "f" .. i .. "-" .. j
                if f.kind == "edit" then
                    add_edit(h, id, f.rel, f.old, f.new, nil)
                else
                    add_write(h, id, f.rel, f.content_in)
                end
            end

            local run = h._runs[1]
            assert.is_true(run.hidden, "run collapsed")
            local inner = pinned_rows(h, run)
            assert.are.equal(6, #inner, "failure + header + 3 file rows + cap row")
            -- Offsets: 0 failure, 1 header, 2..4 files, 5 cap.
            for row_idx, line in ipairs(inner) do
                assert_fits(line, width, "ledger inner row " .. row_idx .. " at width " .. width)
            end

            -- Failure row remains first and non-file.
            assert.is_true(vim.startswith(inner[1], INDENT .. FAIL .. " "), "failure row first")

            -- Directory header ends with "/" and elides with middle ellipsis when narrow.
            local header = inner[2]
            assert.is_true(vim.startswith(header, INDENT .. Tools.GLYPHS.FOLDER), "directory header prefix")
            assert.are.equal("/", header:sub(-1), "directory header keeps trailing slash")
            if width == 60 or width == 40 then
                assert.is_truthy(header:find("…", 1, true), "long directory header elides")
            end

            -- File rows keep head/stat and the filename tail; stats stay right-aligned intact.
            local row1, row2, row3 = inner[3], inner[4], inner[5]
            assert.is_true(
                vim.startswith(row1, FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  "),
                "edit row head"
            )
            assert.is_true(
                vim.startswith(row2, FILE_INDENT .. Tools.get_tool_icon("edit") .. " edit  "),
                "edit row head 2"
            )
            assert.is_true(
                vim.startswith(row3, FILE_INDENT .. Tools.get_tool_icon("write") .. " write  "),
                "write row head"
            )
            assert.are.equal("  +2 -1", row1:sub(-7), "row1 stat intact")
            assert.are.equal("  +4", row2:sub(-4), "row2 stat intact")
            assert.are.equal("  +3 lines", row3:sub(-10), "row3 stat intact")
            assert.is_truthy(row1:find("renderer%.ts  %+2 %-1$"), "long row keeps filename tail and stat")
            if width == 100 then
                assert.is_truthy(row1:find("location-view-renderer.ts", 1, true), "wide row keeps the whole tail")
            elseif width == 60 then
                assert.is_truthy(row1:find("…", 1, true), "long file row elides at 60")
                assert.is_truthy(row1:find("renderer.ts", 1, true), "filename tail survives at 60")
            elseif width == 40 then
                assert.is_truthy(row1:find("…", 1, true), "long file row elides at 40")
                assert.is_truthy(row1:find("renderer.ts", 1, true), "filename tail survives at 40")
            end
            assert.is_truthy(row2:find("types.ts", 1, true), "short file keeps its name")
            assert.is_truthy(row3:find("phase.ts", 1, true), "short write keeps its name")

            -- Cap row stays intact and single-line.
            assert.are.equal(INDENT .. "⋯ +1 more files", inner[6], "cap row")

            -- pinned_paths maps file-row inner offsets only.
            local paths = run.pinned_paths
            assert.is_truthy(paths, "pinned path map present")
            assert.is_nil(paths[0], "failure row is not a file")
            assert.is_nil(paths[1], "header row is not a file")
            assert.are.equal(Path.resolve(files[1].rel, root), paths[2], "file row 1 maps to real path")
            assert.are.equal(Path.resolve(files[2].rel, root), paths[3], "file row 2 maps to real path")
            assert.are.equal(Path.resolve(files[3].rel, root), paths[4], "file row 3 maps to real path")
            assert.is_nil(paths[5], "cap row is not a file")
            local count = 0
            for _ in pairs(paths) do
                count = count + 1
            end
            assert.are.equal(3, count, "only rendered file rows are mapped")

            -- gf is a no-op on failure/header/cap rows and opens the real file on an elided row.
            local summary_row = h:_run_summary_row(run)
            if width == 40 then
                assert.is_truthy(row1:find("…", 1, true), "file row under gf is elided")
                assert.is_false(goto_row(h, win, summary_row + 1), "gf on failure row is a no-op")
                assert.is_false(goto_row(h, win, summary_row + 2), "gf on header row is a no-op")
                assert.is_false(goto_row(h, win, summary_row + 6), "gf on cap row is a no-op")
                assert.is_true(goto_row(h, win, summary_row + 3), "gf resolves an elided file row")
                local opened = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
                local expected = Path.resolve(files[1].rel, root)
                assert.are.equal(
                    vim.uv.fs_realpath(expected),
                    vim.uv.fs_realpath(opened),
                    "gf opens the real file behind the elided row"
                )
            end
        end
    end)

    it(
        "degrades the expanded grouped member footer to classic status when the body already shows the reason",
        function()
            local FAIL = Config.options.labels.tool_failure
            local width = 60
            local long_reason = "error: " .. string.rep("footer reason detail ", 12) .. "tail-marker"
            local output = table.concat({ "banner one", "banner two", long_reason, "banner four" }, "\n")
            local h = new_history(TAB + 60)
            local win = open_window(h, width)
            start_run(h)
            add_failed_bash(h, "footer", "cmd", output)

            local run = h._runs[1]
            local summary_row = h:_run_summary_row(run)
            vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run expands")
            assert.is_true(run.expanded and not run.hidden, "run visible")

            local function footer_row()
                local rows = rows_with(h, FAIL)
                assert.are.equal(1, #rows, "exactly one failure footer")
                return rows[1]
            end
            local function assert_footer()
                local row = footer_row()
                local line = line_at(h, row)
                assert_fits(line, width, "expanded failure footer")
                -- R7: the body (bash output) already contains the stripped reason,
                -- so the footer degrades to the classic whole-row status line.
                assert.are.equal(INDENT .. FAIL .. " error", line, "footer degraded to classic status line")
                assert.are.equal(
                    INDENT .. FAIL .. " error",
                    line,
                    "footer is the status-only line when body shows reason"
                )
                local marks = marks_on(h, row)
                assert.is_true(covered_by(marks, 0, #line, "PiToolError"), "degraded footer whole row PiToolError")
                for _, mark in ipairs(marks) do
                    assert.are_not.equal("PiToolCall", mark.hl, "degraded footer has no overlapping PiToolCall span")
                end
                local bg = false
                for _, mark in ipairs(marks) do
                    if mark.line_hl == "PiToolBody" then
                        bg = true
                        break
                    end
                end
                assert.is_true(bg, "footer line background PiToolBody")
                -- footer does not repeat the reason; the reason survives only in
                -- the member body (visible after member expand, checked by caller)
                assert.is_nil(line:find("footer reason detail", 1, true), "degraded footer does not repeat the reason")
                return line
            end

            local before = assert_footer()

            -- The bash member auto-collapses inside the expanded run; toggling it
            -- keeps the footer's segmented spans intact.
            local block = h._tool_blocks["footer"]
            assert.is_truthy(block, "bash block materialized")
            assert.is_truthy(block.collapsed_inner_lines, "bash member auto-collapsed in the expanded run")
            local header = header_rows(h, "bash")[1]
            assert.is_truthy(header, "bash header present")
            vim.api.nvim_win_set_cursor(win, { header + 1, 0 })
            assert.is_true(h:toggle_tool_block(), "member bash block expands")
            assert.is_true(block.expanded, "bash block expanded")
            assert.are.equal(before, assert_footer(), "footer text unchanged after member expand")

            local header_again = header_rows(h, "bash")[1]
            vim.api.nvim_win_set_cursor(win, { header_again + 1, 0 })
            assert.is_true(h:toggle_tool_block(), "member bash block collapses")
            assert.is_false(block.expanded, "bash block collapsed")
            assert.are.equal(before, assert_footer(), "footer text unchanged after member collapse")
        end
    )

    it(
        "keeps the reason footer when the expanded body does not contain the reason (edit rejected, diff body)",
        function()
            local FAIL = Config.options.labels.tool_failure
            local h = new_history(TAB + 63)
            local win = open_window(h, 80)
            start_run(h)
            -- edit fails with a reason that is NOT in its rendered body (the body
            -- is the diff): footer must keep carrying the reason (R7 keep path).
            add_edit(h, "e-rejected", "src/x.ts", "old line", "new line", "✗ oldText not found in src/x.ts")
            local run = h._runs[1]
            local summary_row = h:_run_summary_row(run)
            vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run expands")
            local footer_rows = rows_with(h, FAIL)
            assert.are.equal(1, #footer_rows, "exactly one failure footer")
            local line = line_at(h, footer_rows[1])
            assert.is_truthy(
                line:find("oldText not found", 1, true),
                "footer carries the reason when body lacks it: " .. line
            )
            assert.are_not.equal(INDENT .. FAIL .. " error", line, "footer is not degraded when body lacks the reason")
            local marks = marks_on(h, footer_rows[1])
            local label_end = #INDENT + #FAIL
            assert.is_true(covered_by(marks, #INDENT, label_end, "PiToolError"), "footer glyph PiToolError")
            assert.is_true(covered_by(marks, label_end + 1, #line, "PiToolCall"), "footer reason PiToolCall")
        end
    )

    it("keeps the reason footer for an empty-body grouped failure", function()
        local FAIL = Config.options.labels.tool_failure
        local h = new_history(TAB + 64)
        local win = open_window(h, 80)
        start_run(h)
        add_failed_bash(h, "empty-body", "cmd", "error: empty body reason")
        -- Expand; bash body shows the output line, so this is the degrade path
        -- unless output is empty. Use an empty-output failure instead:
        h:clear()
        local h2 = new_history(TAB + 65)
        local win2 = open_window(h2, 80)
        start_run(h2)
        h2:on_tool_start("bash", "empty2", { command = "cmd" })
        wait_for(function()
            local b = h2._tool_blocks["empty2"]
            return b ~= nil and b.run ~= nil
        end, "empty2 started")
        h2:on_tool_end("bash", "empty2", txt(""), true)
        wait_for(function()
            local b = h2._tool_blocks["empty2"]
            return b ~= nil and b.finished == true
        end, "empty2 finished")
        pump(30)
        local run2 = h2._runs[1]
        local sr = h2:_run_summary_row(run2)
        vim.api.nvim_win_set_cursor(win2, { sr + 1, 0 })
        assert.is_true(h2:toggle_run_block(), "run expands (empty body)")
        local rows = rows_with(h2, FAIL)
        assert.are.equal(1, #rows, "one failure footer for empty-body failure")
        local line = line_at(h2, rows[1])
        -- Empty result -> reason falls back to status; footer must not degrade
        -- to a duplicate reason row, it stays a single status footer.
        assert.are.equal(
            INDENT .. FAIL .. " error",
            line,
            "empty-body failure footer is the status line (fallback reason)"
        )
    end)

    it("keeps the classic status footer for classic mode and breaker tools", function()
        local FAIL = Config.options.labels.tool_failure
        Config.options.assistant_render = "classic"
        local h = new_history(TAB + 61)
        open_window(h, 60)
        h:on_agent_start(os.time())
        wait_for(function()
            return h._agent_start_time ~= nil
        end, "classic turn start")
        h:on_tool_start("bash", "classic-fail", { command = "make" })
        wait_for(function()
            return h._tool_blocks["classic-fail"] ~= nil
        end, "classic bash started")
        h:on_tool_end("bash", "classic-fail", txt("error: boom"), true)
        wait_for(function()
            local b = h._tool_blocks["classic-fail"]
            return b ~= nil and b.finished == true
        end, "classic bash finished")
        pump(40)
        local classic_footer = rows_with(h, FAIL)[1]
        assert.is_truthy(classic_footer, "classic failure footer present")
        assert.are.equal(INDENT .. FAIL .. " error", line_at(h, classic_footer), "classic footer stays status-only")
        assert.is_truthy(table.concat(lines_of(h), "\n"):find("error: boom", 1, true), "classic body keeps output")

        -- A breaker tool (todo_write) stays standalone in grouped mode and also
        -- keeps the classic status footer.
        Config.options.assistant_render = "grouped"
        local h2 = new_history(TAB + 62)
        open_window(h2, 60)
        h2:on_agent_start(os.time())
        wait_for(function()
            return h2._agent_start_time ~= nil
        end, "grouped turn start")
        h2:on_tool_start("todo_write", "todo-fail", {
            todos = { { content = "task", status = "pending" } },
        })
        wait_for(function()
            return h2._tool_blocks["todo-fail"] ~= nil
        end, "todo_write started")
        h2:on_tool_end("todo_write", "todo-fail", txt("error: checklist broke"), true)
        wait_for(function()
            local b = h2._tool_blocks["todo-fail"]
            return b ~= nil and b.finished == true
        end, "todo_write finished")
        pump(40)
        assert.are.equal(0, #h2._runs, "breaker does not open a grouped run")
        local breaker_footer = rows_with(h2, FAIL)[1]
        assert.is_truthy(breaker_footer, "breaker failure footer present")
        assert.are.equal(
            INDENT .. FAIL .. " error",
            line_at(h2, breaker_footer),
            "breaker tool keeps the classic status footer"
        )
    end)

    it("refits collapsed rows on resize, preserves state, and restores the wide view", function()
        local root = make_temp_dir()
        local rel = "src/very/deep/directory/tree/for/resize/gf/TargetFile.ts"
        write_file(root, rel, "one\n")
        local long_cmd = "bun test " .. string.rep("feature/", 12) .. "spec.lua"
        local long_reason = "error: " .. string.rep("expected token rejection ", 12) .. "tail"

        local h = new_history(TAB + 70)
        local win = open_window(h, 100)
        h:set_cwd(root)
        start_run(h)
        add_failed_bash(h, "resize-fail", long_cmd, long_reason)
        add_edit(h, "resize-edit", rel, "one", "two")

        local run = h._runs[1]
        assert.is_true(run.hidden, "run collapsed at 100")
        local baseline = pinned_rows(h, run)
        assert.are.equal(2, #baseline, "failure + file row")
        local paths_before = vim.deepcopy(run.pinned_paths)
        local summary_row = h:_run_summary_row(run)
        local copy_before = h:copy_target_at(summary_row)
        assert.is_truthy(copy_before and copy_before.kind == "run", "summary has a run copy target")
        local _, baseline_detail, _ = split_failure(baseline[1])
        assert.is_truthy(baseline_detail, "wide view keeps the failure detail")
        assert.is_truthy(baseline_detail:find("…", 1, true), "wide view elides the long detail")

        -- Coalesced shrink: two resize events before the loop pumps only the
        -- final 40-column width is applied, without toggling the run.
        resize_window(win, 60)
        resize_window(win, 40)
        pump(180)
        assert.is_true(run.hidden, "resize does not toggle the run")
        assert.is_false(run.expanded, "resize leaves the run collapsed")
        local narrow = pinned_rows(h, run)
        for _, line in ipairs(narrow) do
            assert_fits(line, 40, "resized row")
        end
        local _, narrow_detail, _ = split_failure(narrow[1])
        assert.is_nil(narrow_detail, "narrow refit drops the failure detail")
        assert.is_truthy(narrow[2]:find("…", 1, true), "narrow refit elides the ledger path")
        assert.is_true(vim.deep_equal(paths_before, run.pinned_paths), "pinned_paths preserved across shrink")
        local copy_after = h:copy_target_at(summary_row)
        assert.is_truthy(copy_after, "copy target still resolves after shrink")
        assert.are.equal(copy_before.kind, copy_after.kind, "copy target kind preserved")
        assert.is_truthy(copy_after.text:find("bun test", 1, true), "copy still carries the member command")
        assert.is_truthy(copy_after.text:find("TargetFile.ts", 1, true), "copy still carries the member path")

        -- Widen restores the wide pinned view byte-for-byte.
        resize_window(win, 100)
        pump(180)
        local restored = pinned_rows(h, run)
        assert.are.same(baseline, restored, "widening restores the exact wide pinned view")
        assert.is_true(vim.deep_equal(paths_before, run.pinned_paths), "pinned_paths unchanged after widen")
        assert.is_true(run.hidden and not run.expanded, "state preserved after widen")

        -- Toggle still works after resize, and collapse restores the fitted view.
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "run expands after resize")
        assert.is_false(run.hidden, "run visible")
        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "run collapses again")
        assert.are.same(baseline, pinned_rows(h, run), "collapse restores the wide view")

        -- Shrink again and gf on the elided ledger row opens the real file.
        resize_window(win, 40)
        pump(180)
        local narrow2 = pinned_rows(h, run)
        assert.are.equal(2, #narrow2, "failure + file row after shrink")
        local file_offset = 1
        assert.is_truthy(narrow2[file_offset + 1]:find("…", 1, true), "file row elided after shrink")
        assert.is_truthy(
            narrow2[file_offset + 1]:find("File%.ts  %+1 %-1$"),
            "elided file row keeps filename tail and stat"
        )
        local file_row = summary_row + 1 + file_offset
        assert.is_true(goto_row(h, win, file_row), "gf works after resize")
        local opened = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
        assert.are.equal(
            vim.uv.fs_realpath(root .. "/" .. rel),
            vim.uv.fs_realpath(opened),
            "gf opens the real file after resize"
        )
    end)

    it("builds a hidden run at the 80-column fallback and refits when set_win attaches a 40-column window", function()
        local long_cmd = "bun test " .. string.rep("feature/", 12) .. "spec.lua"
        local long_reason = "error: " .. string.rep("expected token rejection ", 12) .. "tail"
        local h = new_history(TAB + 80)
        start_run(h)
        add_failed_bash(h, "nowin", long_cmd, long_reason)

        local run = h._runs[1]
        assert.is_true(run.hidden, "run collapsed without a window")
        assert.is_nil(h:win(), "no window attached yet")
        local fallback = pinned_rows(h, run)
        assert_fits(fallback[1], 80, "fallback 80-column row")
        local _, detail, _ = split_failure(fallback[1])
        assert.is_truthy(detail, "80-column fallback keeps a detail share")

        local win = open_window(h, 40)
        pump(180)
        local fitted = pinned_rows(h, run)
        assert_fits(fitted[1], 40, "set_win 40-column refit")
        local _, detail40, _ = split_failure(fitted[1])
        assert.is_nil(detail40, "set_win 40-column refit drops the detail")
        assert.is_true(vim.fn.strdisplaywidth(fitted[1]) < vim.fn.strdisplaywidth(fallback[1]), "row got narrower")
        assert.is_true(run.hidden, "set_win does not toggle the run")
        assert.is_true(win > 0)
    end)

    it("falls back to status reasons for empty, non-text, rejected, aborted and mark-only failures", function()
        local FAIL = Config.options.labels.tool_failure
        local cases = {
            { id = "empty", result = txt(""), reason = "error" },
            {
                id = "nontext",
                result = { content = { { type = "image", data = "AAAA", mimeType = "image/png" } } },
                reason = "error",
            },
            {
                id = "rejected-text",
                result = txt("[rejected] user denied the change"),
                reason = "user denied the change",
            },
            { id = "rejected-only", result = txt("[rejected]"), reason = "rejected" },
            { id = "aborted-text", result = txt("[aborted] Operation aborted"), reason = "Operation aborted" },
            { id = "aborted-only", result = txt("[aborted]"), reason = "aborted" },
            { id = "plain-aborted", result = txt("aborted"), reason = "aborted" },
            { id = "mark-only", result = txt("✗"), reason = "error" },
        }
        for i, case in ipairs(cases) do
            local h = new_history(TAB + 90 + i)
            open_window(h, 100)
            start_run(h)
            h:on_tool_start("bash", "case-" .. case.id, { command = "cmd" })
            wait_for(function()
                local b = h._tool_blocks["case-" .. case.id]
                return b ~= nil and b.run ~= nil
            end, "case " .. case.id .. " started")
            h:on_tool_end("bash", "case-" .. case.id, case.result, true)
            wait_for(function()
                local b = h._tool_blocks["case-" .. case.id]
                local m = h._runs[1] and h._runs[1].members[1]
                return (b ~= nil and b.finished == true) or (m ~= nil and m.finished == true)
            end, "case " .. case.id .. " finished")
            pump(30)

            local run = h._runs[1]
            local inner = pinned_rows(h, run)
            assert.are.equal(1, #inner, "one row for " .. case.id)
            local line = inner[1]
            assert_fits(line, 100, "fallback case " .. case.id)
            local _, detail, reason = split_failure(line)
            assert.are.equal("cmd", detail, "detail intact for " .. case.id)
            assert.are.equal(case.reason, reason, "fallback reason for " .. case.id)
            assert.is_true(vim.startswith(line, INDENT .. FAIL .. " "), "failure grammar for " .. case.id)
        end
    end)
end)
