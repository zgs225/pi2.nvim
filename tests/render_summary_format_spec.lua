-- Quiet render (assistant_render = "grouped"): the pure summary-formatting
-- helpers in lua/pi/ui/chat/tools.lua, plus the `edit`/`write` guarantee that
-- the rendered diff is never collapsed away.
--
-- Regression this locks: `edit` used to declare `output_visible = 0`, so
-- _maybe_collapse_tool() replaced the block body with the path line alone and
-- dropped the whole diff — with no marker saying something was hidden. The
-- diff IS the input of an edit (DESIGN §5.4): it must stay visible at any
-- length and any window width, which is what `always_expanded = true` gives.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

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

--- Live-event shaped tool result.
---@param text string
---@return table
local function result_text(text)
    return { content = { { type = "text", text = text } } }
end

---@param buf integer
---@param sub string
---@return boolean
local function has_row(buf, sub)
    return #rows_with(buf, sub) > 0
end

describe("quiet render summary formatting", function()
    before_each(function()
        Config.options.render = { engine = "builtin" }
        -- Pin the classic layout: these specs assert tool mechanics, not the
        -- grouped run renderer, so they must stay valid either way.
        Config.options.assistant_render = "classic"
        require("pi.ui.render")._reset()
    end)

    after_each(function()
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        require("pi.ui.render")._reset()
    end)

    describe("run_breakdown", function()
        it("returns an empty string for empty or malformed input", function()
            assert.are.equal("", Tools.run_breakdown({}))
            assert.are.equal("", Tools.run_breakdown(nil))
            assert.are.equal("", Tools.run_breakdown("read"))
        end)

        it("uses the bare display name for a single call", function()
            assert.are.equal("read", Tools.run_breakdown({ "read" }))
        end)

        it("counts repeats in first-appearance order", function()
            assert.are.equal("2 reads, grep", Tools.run_breakdown({ "read", "read", "grep" }))
            assert.are.equal("grep, 2 reads", Tools.run_breakdown({ "grep", "read", "read" }))
            assert.are.equal(
                "2 reads, 2 greps, 3 bash",
                Tools.run_breakdown({
                    "read",
                    "read",
                    "grep",
                    "grep",
                    "bash",
                    "bash",
                    "bash",
                })
            )
        end)

        it("pluralises the tools that have a plural form", function()
            assert.are.equal("2 writes", Tools.run_breakdown({ "write", "write" }))
            assert.are.equal("2 edits", Tools.run_breakdown({ "edit", "edit" }))
            assert.are.equal("2 finds", Tools.run_breakdown({ "find", "find" }))
            assert.are.equal("2 ls", Tools.run_breakdown({ "ls", "ls" }))
        end)

        it("keeps unknown tool names unchanged", function()
            assert.are.equal("2 codemode", Tools.run_breakdown({ "codemode", "codemode" }))
            assert.are.equal("2 my_ext_tool", Tools.run_breakdown({ "my_ext_tool", "my_ext_tool" }))
        end)
    end)

    describe("edit_diffstat", function()
        it("sums added/removed lines of an edit's replacements", function()
            local stat = Tools.edit_diffstat("edit", {
                path = "a.lua",
                edits = { { oldText = "a\nb\nc", newText = "a\nx\ny\nc" } },
            })
            assert.are.equal("+2 -1", stat)
        end)

        it("sums every replacement in one call", function()
            local stat = Tools.edit_diffstat("edit", {
                edits = {
                    { oldText = "one", newText = "two" },
                    { oldText = "three", newText = "four\nfive" },
                },
            })
            assert.are.equal("+3 -2", stat)
        end)

        it("accepts the legacy top-level oldText/newText pair", function()
            assert.are.equal("+1 -1", Tools.edit_diffstat("edit", { oldText = "one", newText = "two" }))
        end)

        it("returns nil when nothing changes", function()
            assert.is_nil(Tools.edit_diffstat("edit", { edits = { { oldText = "same", newText = "same" } } }))
        end)

        it("returns nil for missing/malformed arguments", function()
            assert.is_nil(Tools.edit_diffstat("edit", nil))
            assert.is_nil(Tools.edit_diffstat("edit", {}))
            assert.is_nil(Tools.edit_diffstat("edit", { edits = "nope" }))
            assert.is_nil(Tools.edit_diffstat("edit", { edits = { {} } }))
            -- Not an edit/write tool at all.
            assert.is_nil(Tools.edit_diffstat("read", { path = "a.lua" }))
        end)

        it("counts the lines a write creates", function()
            assert.are.equal("+3 lines", Tools.edit_diffstat("write", { content = "l1\nl2\nl3\n" }))
            assert.are.equal("+1 lines", Tools.edit_diffstat("write", { content = "only" }))
        end)

        it("returns nil for a write with no content", function()
            assert.is_nil(Tools.edit_diffstat("write", { content = "" }))
            assert.is_nil(Tools.edit_diffstat("write", { content = "\n\n" }))
            assert.is_nil(Tools.edit_diffstat("write", {}))
        end)
    end)

    describe("tool_error_summary", function()
        it("returns nil when the call did not fail", function()
            assert.is_nil(Tools.tool_error_summary("bash", result_text("error: boom"), false))
            assert.is_nil(Tools.tool_error_summary("bash", "error: boom", nil))
        end)

        it("picks the first error-looking line of a failed bash result", function()
            local summary = Tools.tool_error_summary(
                "bash",
                result_text("$ npm test\nbuilding…\nerror: cannot find module 'x'\nsee log"),
                true
            )
            assert.are.equal("error: cannot find module 'x'", summary)
        end)

        it("flattens an inline (string) error", function()
            assert.are.equal(
                "command failed: exit 1",
                Tools.tool_error_summary("bash", "command failed: exit 1", true, { command = "false" })
            )
        end)

        it("prefers a matching line over an earlier banner", function()
            local summary = Tools.tool_error_summary("edit", result_text("rejected\n✗ oldText not found"), true)
            assert.are.equal("✗ oldText not found", summary)
        end)

        it("falls back to the first non-empty line when nothing matches", function()
            assert.are.equal(
                "something odd happened",
                Tools.tool_error_summary("bash", result_text("\n\nsomething odd happened\nmore"), true)
            )
        end)

        it("collapses tabs and runs of whitespace into single spaces", function()
            assert.are.equal("fail here because", Tools.tool_error_summary("bash", "fail here\t  because", true))
        end)

        it("truncates a long error line with an ellipsis", function()
            local summary = Tools.tool_error_summary("bash", "error: " .. string.rep("y", 400), true)
            assert.is_not_nil(summary)
            assert.is_true(vim.fn.strdisplaywidth(summary) <= 120, "summary must fit a 120-column row")
            assert.is_not_nil(summary:find("…", 1, true), "truncated summary carries an ellipsis")
        end)

        it("never errors on nil/odd input", function()
            assert.is_nil(Tools.tool_error_summary("bash", nil, true))
            assert.is_nil(Tools.tool_error_summary("bash", 42, true))
            assert.is_nil(Tools.tool_error_summary("bash", { content = {} }, true))
        end)
    end)

    describe("tool_row_detail", function()
        it("reuses the renderer's inline_text", function()
            assert.are.equal("a.lua", Tools.tool_row_detail("read", { path = "a.lua" }))
        end)

        it("falls back to the identifying argument of a block tool", function()
            assert.are.equal("ls -la", Tools.tool_row_detail("bash", { command = "ls -la" }))
            assert.are.equal("needle", Tools.tool_row_detail("grep", { pattern = "needle" }))
        end)

        it("returns nil without arguments", function()
            assert.is_nil(Tools.tool_row_detail("read", nil))
            assert.is_nil(Tools.tool_row_detail("bash", {}))
        end)

        it("shortens edit/write paths relative to the session cwd", function()
            local base = "/work/project"
            assert.are.equal(
                "apps/web/src/Foo.vue",
                Tools.tool_row_detail("edit", { path = base .. "/apps/web/src/Foo.vue" }, base)
            )
            assert.are.equal("lua/pi/init.lua", Tools.tool_row_detail("write", { path = "lua/pi/init.lua" }, base))
            assert.are.equal("a/b.txt", Tools.tool_row_detail("write", { file_path = base .. "/a/b.txt" }, base))
            assert.are.equal(
                "/opt/outside/File.lua",
                Tools.tool_row_detail("edit", { path = "/opt/outside/File.lua" }, base),
                "outside the workspace and home stays absolute"
            )
            assert.is_nil(Tools.tool_row_detail("edit", {}))
            assert.is_nil(Tools.tool_row_detail("write", { path = "  " }))
        end)
    end)

    describe("tool_error_line", function()
        it("returns nil when the call did not fail or the result has no text", function()
            assert.is_nil(Tools.tool_error_line("bash", result_text("error: boom"), false))
            assert.is_nil(Tools.tool_error_line("bash", "error: boom", nil))
            assert.is_nil(Tools.tool_error_line("bash", nil, true))
            assert.is_nil(Tools.tool_error_line("bash", 42, true))
            assert.is_nil(Tools.tool_error_line("bash", { content = {} }, true))
            assert.is_nil(Tools.tool_error_line("bash", { content = { { type = "image" } } }, true))
        end)

        it("picks the first error-looking line without truncating it", function()
            local line = Tools.tool_error_line(
                "bash",
                result_text("$ npm test\nbuilding…\nerror: cannot find module 'x'\nsee log"),
                true
            )
            assert.are.equal("error: cannot find module 'x'", line)

            local long = "error: " .. string.rep("y", 400)
            local raw = Tools.tool_error_line("bash", result_text("banner\n" .. long .. "\nmore"), true)
            assert.are.equal(long, raw, "the raw reason stays untruncated for the width fitter")
            assert.is_nil(raw:find("…", 1, true), "no ellipsis is added before width fitting")
        end)

        it("flattens and falls back to the first non-empty line", function()
            assert.are.equal(
                "something odd happened",
                Tools.tool_error_line("bash", result_text("\n\nsomething odd happened\nmore"), true)
            )
            assert.are.equal("fail here because", Tools.tool_error_line("bash", "fail here\t  because", true))
            assert.are.equal(
                "user denied the change",
                Tools.tool_error_line("edit", result_text("[rejected] user denied the change"), true)
            )
            assert.is_nil(
                Tools.tool_error_line("edit", result_text("[rejected]"), true),
                "a status-only prefix leaves no reason text (the row falls back to status)"
            )
        end)

        it("keeps a leading failure mark for strip_failure_mark to remove", function()
            assert.are.equal(
                "✗ oldText not found",
                Tools.tool_error_line("edit", result_text("rejected\n✗ oldText not found"), true)
            )
        end)
    end)

    describe("strip_failure_mark", function()
        it("strips the common failure marks and the configured label", function()
            assert.are.equal("rejects an expired token", Tools.strip_failure_mark("✗ rejects an expired token"))
            assert.are.equal("boom", Tools.strip_failure_mark("✘ boom"))
            assert.are.equal("nope", Tools.strip_failure_mark("✕ nope"))
            assert.are.equal("nope", Tools.strip_failure_mark("× nope"))
            assert.are.equal("boom", Tools.strip_failure_mark("FAIL boom", "FAIL"))
            local label = Config.options.labels.tool_failure
            assert.are.equal("boom", Tools.strip_failure_mark(label .. " boom"), "default configured label")
            assert.are.equal("twice", Tools.strip_failure_mark("✗ ✘ twice"), "repeated marks strip")
            assert.are.equal("boom", Tools.strip_failure_mark("  ✗   boom  "))
        end)

        it("leaves marks inside the text and plain reasoning untouched", function()
            assert.are.equal("boom ✗ later", Tools.strip_failure_mark("boom ✗ later"))
            assert.are.equal("rejects an expired token", Tools.strip_failure_mark("rejects an expired token"))
            assert.are.equal("", Tools.strip_failure_mark("✗"))
            assert.are.equal("", Tools.strip_failure_mark(""))
            assert.are.equal("", Tools.strip_failure_mark(nil))
        end)
    end)

    describe("truncate_line", function()
        it("returns the sanitized line unchanged when it fits or max_width is non-positive", function()
            assert.are.equal("abc", Tools.truncate_line("abc", 10))
            assert.are.equal("abc", Tools.truncate_line("abc", 3))
            assert.are.equal("abc", Tools.truncate_line("abc", 0))
            assert.are.equal("\27[31mred\27[0m", "\27[31mred\27[0m")
            assert.are.equal("red", Tools.truncate_line("\27[31mred\27[0m", 10), "ANSI is stripped")
        end)

        it("middle-elides with the 40/60 head/tail split and a single ellipsis", function()
            local out = Tools.truncate_line("abcdefghijklmnopqrstuvwxyz", 20)
            assert.are.equal("abcdefg…opqrstuvwxyz", out)
            assert.are.equal(20, vim.fn.strdisplaywidth(out))
            local _, count = out:gsub("…", "")
            assert.are.equal(1, count, "exactly one ellipsis")
        end)

        it("is UTF-8 safe for wide-character lines", function()
            local line = string.rep("中", 10) -- 20 display columns
            local out = Tools.truncate_line(line, 11)
            assert.is_true(vim.fn.strdisplaywidth(out) <= 11, "fits the display budget")
            assert.is_nil(out:find("\239\191\189", 1, true), "no replacement character")
            assert.are.equal("…" .. string.rep("中", 5), out)
        end)
    end)

    describe("edit / write diffs stay visible", function()
        ---@param name string
        ---@return boolean
        local function is_always_expanded(name)
            return Tools.get_renderer(name).always_expanded == true
        end

        it("marks edit and write as never-collapsing", function()
            assert.is_true(is_always_expanded("edit"))
            assert.is_true(is_always_expanded("write"))
        end)

        it("keeps the whole edit diff after the tool ends", function()
            local h = History.new(931)
            h:on_tool_start("edit", "e1", {
                path = "src/auth.ts",
                edits = {
                    {
                        oldText = "const payload = verify(refreshToken)\nif (!payload) return res.status(401)",
                        newText = "const payload = verify(refreshToken)\n"
                            .. "if (!payload || payload.exp * 1000 < Date.now()) {\n"
                            .. "  return res.status(401)\n}",
                    },
                },
            })
            pump()
            h:on_tool_end("edit", "e1", result_text("ok"), false)
            pump(150)

            local buf = h:buf()
            local block = h._tool_blocks["e1"]
            assert.are.equal(true, block.expanded, "an edit block is never collapsed")
            assert.is_nil(block.collapsed_inner_lines, "no collapsed view is stored for an edit")
            assert.is_true(has_row(buf, "src/auth.ts"), "the path body line is rendered")
            assert.is_true(has_row(buf, "- if (!payload) return res.status(401)"), "the removed line survives")
            assert.is_true(has_row(buf, "+   return res.status(401)"), "the added lines survive")
            assert.is_true(has_row(buf, "+ }"), "the last added line survives")
            -- The whole diff survives: no elision marker anywhere.
            assert.are.equal(0, #rows_with(buf, "…"), "no elision marker for an edit")
            assert.are.equal(0, #rows_with(buf, " +1 lines"), "no input elision for an edit")
        end)

        it("keeps every hunk of a multi-edit diff after the tool ends", function()
            local h = History.new(932)
            h:on_tool_start("edit", "e2", {
                path = "x.lua",
                edits = {
                    { oldText = "two", newText = "TWO" },
                    { oldText = "six", newText = "SIX" },
                },
            })
            pump()
            h:on_tool_end("edit", "e2", result_text("ok"), false)
            pump(150)

            local buf = h:buf()
            assert.is_true(has_row(buf, "- two"), "first hunk's removed line survives")
            assert.is_true(has_row(buf, "+ TWO"), "first hunk's added line survives")
            assert.is_true(has_row(buf, "- six"), "second hunk's removed line survives")
            assert.is_true(has_row(buf, "+ SIX"), "second hunk's added line survives")
        end)

        it("keeps the written file's diff after the tool ends", function()
            local h = History.new(933)
            local tmp = vim.fn.tempname()
            vim.fn.writefile({ "a", "b", "c" }, tmp)

            h:on_tool_start("write", "w1", { path = tmp, content = "a\nB\nc\n" })
            pump()
            h:on_tool_end("write", "w1", {}, false)
            pump(150)

            local buf = h:buf()
            local block = h._tool_blocks["w1"]
            assert.are.equal(true, block.expanded, "a write block is never collapsed")
            assert.is_nil(block.collapsed_inner_lines, "no collapsed view is stored for a write")
            assert.is_true(has_row(buf, "- b"), "the replaced line survives")
            assert.is_true(has_row(buf, "+ B"), "the new line survives")
        end)

        it("never width-elides a wide diff", function()
            local h = History.new(934)
            local win = vim.api.nvim_get_current_win()
            vim.api.nvim_win_set_width(win, 20)
            h:set_win(win)

            local long = "const value = " .. string.rep("x", 200)
            h:on_tool_start("write", "w2", { path = "wide.lua", content = long .. "\n" })
            pump()
            h:on_tool_end("write", "w2", {}, false)
            pump(150)

            local buf = h:buf()
            local block = h._tool_blocks["w2"]
            assert.is_nil(block.collapsed_inner_lines, "a narrow window must not collapse a write")
            assert.is_true(has_row(buf, string.rep("x", 200)), "the long line is rendered in full")
            assert.are.equal(0, #rows_with(buf, "…"), "no width elision on a wide diff")
        end)
    end)
end)
