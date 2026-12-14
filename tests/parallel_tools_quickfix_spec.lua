-- Parallel tool calls — quickfix emission-order precedence (L1 case 11, Q1).
--
-- Two grep/find calls in one assistant turn finish out of emission order. The
-- quickfix list belongs to the latest-emitted call, never to whichever call
-- happened to complete last; legacy callers without a seq keep the old
-- last-completion-wins behaviour. Pending args/seq are cleaned on every end
-- path so a stale stash cannot leak into a later call.

describe("parallel tool calls: quickfix", function()
    local Quickfix
    local Config
    local cwd

    before_each(function()
        package.loaded["pi.quickfix"] = nil
        package.loaded["pi.config"] = nil
        Quickfix = require("pi.quickfix")
        Config = require("pi.config")
        Config.setup({})
        Quickfix._reset()
        cwd = vim.fn.getcwd()
        vim.fn.setqflist({}, "r")
    end)

    after_each(function()
        Quickfix._reset()
        Config.setup({})
        vim.fn.setqflist({}, "r")
    end)

    ---@param text string
    ---@return table
    local function grep_result(text)
        return { content = { { type = "text", text = text } } }
    end

    ---@param pattern string
    ---@param file string
    ---@return table
    local function result_for(pattern, file)
        return grep_result(file .. ":1: " .. pattern)
    end

    local function qf()
        return vim.fn.getqflist()
    end

    local function title()
        return vim.fn.getqflist({ title = 1 }).title
    end

    it("keeps the later-emitted call's list when the earlier call completes late", function()
        Quickfix.on_tool_start("grep", "call_a", { pattern = "AAA" }, 1)
        Quickfix.on_tool_start("grep", "call_b", { pattern = "BBB" }, 2)

        -- B (seq 2) finishes first and owns the list.
        Quickfix.on_tool_end("grep", "call_b", result_for("from-B", "src/b.ts"), false, cwd)
        assert.are.equal("pi grep: BBB", title())
        local list_b = qf()
        assert.are.equal(1, #list_b)
        assert.are.equal("from-B", list_b[1].text)
        assert.are.equal(cwd .. "/src/b.ts", vim.fn.bufname(list_b[1].bufnr))

        -- A (seq 1) finishes late: its older-emission result must not overwrite B.
        Quickfix.on_tool_end("grep", "call_a", result_for("from-A", "src/a.ts"), false, cwd)
        assert.are.equal("pi grep: BBB", title())
        local list_after = qf()
        assert.are.equal(1, #list_after)
        assert.are.equal("from-B", list_after[1].text)
        assert.are.equal(cwd .. "/src/b.ts", vim.fn.bufname(list_after[1].bufnr))
    end)

    it("lets the later-emitted call update the list when it completes after the earlier one", function()
        Quickfix.on_tool_start("grep", "call_a", { pattern = "AAA" }, 1)
        Quickfix.on_tool_start("grep", "call_b", { pattern = "BBB" }, 2)

        Quickfix.on_tool_end("grep", "call_a", result_for("from-A", "src/a.ts"), false, cwd)
        assert.are.equal("pi grep: AAA", title())
        assert.are.equal("from-A", qf()[1].text)

        Quickfix.on_tool_end("grep", "call_b", result_for("from-B", "src/b.ts"), false, cwd)
        assert.are.equal("pi grep: BBB", title())
        assert.are.equal("from-B", qf()[1].text)
        assert.are.equal(cwd .. "/src/b.ts", vim.fn.bufname(qf()[1].bufnr))
    end)

    it("preserves legacy last-completion-wins behaviour when seq is nil", function()
        Quickfix.on_tool_start("grep", "old", { pattern = "old" })
        Quickfix.on_tool_start("grep", "new", { pattern = "new" })

        Quickfix.on_tool_end("grep", "new", result_for("from-new", "src/new.ts"), false, cwd)
        assert.are.equal("pi grep: new", title())
        assert.are.equal("from-new", qf()[1].text)

        Quickfix.on_tool_end("grep", "old", result_for("from-old", "src/old.ts"), false, cwd)
        assert.are.equal("pi grep: old", title())
        assert.are.equal("from-old", qf()[1].text)
    end)

    it("cleans up stashed args on disabled, errored and empty-result end paths", function()
        -- Disabled tool path: end returns early but consumes the stash.
        Config.setup({ quickfix = { grep = false } })
        Quickfix.on_tool_start("grep", "disabled", { pattern = "secret" }, 1)
        Quickfix.on_tool_end("grep", "disabled", result_for("x", "src/x.ts"), false, cwd)
        assert.are.equal(0, #qf())

        Config.setup({ quickfix = { grep = true } })
        -- The stash is gone, so the title falls back to the plain tool name.
        Quickfix.on_tool_end("grep", "disabled", result_for("x", "src/x.ts"), false, cwd)
        assert.are.equal("pi grep", title())
        assert.are.equal(1, #qf())

        -- Error path also consumes the stash.
        Quickfix.on_tool_start("grep", "errored", { pattern = "errp" }, 2)
        Quickfix.on_tool_end("grep", "errored", result_for("err", "src/e.ts"), true, cwd)
        Quickfix.on_tool_end("grep", "errored", grep_result("src/e2.ts:1: recovered"), false, cwd)
        assert.are.equal("pi grep", title())

        -- Missing/empty result path consumes the stash.
        Quickfix.on_tool_start("grep", "emptied", { pattern = "emptyp" }, 3)
        Quickfix.on_tool_end("grep", "emptied", { content = { { type = "text", text = "no matches" } } }, false, cwd)
        Quickfix.on_tool_end("grep", "emptied", grep_result("src/e3.ts:1: later"), false, cwd)
        assert.are.equal("pi grep", title())
    end)

    it("titles find results with the stashed pattern and honours seq precedence", function()
        Config.setup({ quickfix = { find = true } })
        local find_result = { content = { { type = "text", text = "src/a.ts\nsrc/b.py" } } }

        Quickfix.on_tool_start("find", "f_old", { pattern = "*.py" }, 1)
        Quickfix.on_tool_start("find", "f_new", { pattern = "*.ts" }, 2)

        Quickfix.on_tool_end("find", "f_new", { content = { { type = "text", text = "src/new.ts" } } }, false, cwd)
        assert.are.equal("pi find: *.ts", title())
        assert.are.equal(cwd .. "/src/new.ts", vim.fn.bufname(qf()[1].bufnr))

        Quickfix.on_tool_end("find", "f_old", find_result, false, cwd)
        assert.are.equal("pi find: *.ts", title())
        assert.are.equal(cwd .. "/src/new.ts", vim.fn.bufname(qf()[1].bufnr))
    end)

    it("resets last_applied_seq and pending args in _reset", function()
        Quickfix.on_tool_start("grep", "high", { pattern = "high" }, 5)
        Quickfix.on_tool_end("grep", "high", result_for("high", "src/high.ts"), false, cwd)
        assert.are.equal("pi grep: high", title())

        -- Without the reset, seq 1 would be ignored behind last_applied_seq=5.
        Quickfix._reset()
        Quickfix.on_tool_start("grep", "low", { pattern = "low" }, 1)
        Quickfix.on_tool_end("grep", "low", result_for("low", "src/low.ts"), false, cwd)
        assert.are.equal("pi grep: low", title())
        assert.are.equal("low", qf()[1].text)

        -- _reset also drops a stash that was never ended.
        Quickfix.on_tool_start("grep", "stale", { pattern = "stale" }, 2)
        Quickfix._reset()
        Quickfix.on_tool_end("grep", "stale", grep_result("src/s.ts:1: fresh"), false, cwd)
        assert.are.equal("pi grep", title())
    end)
end)
