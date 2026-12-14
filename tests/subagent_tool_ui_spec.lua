local Config = require("pi.config")
local SubToolUi = require("pi.subsessions.tool_ui")
local Manifest = require("pi.subsessions.manifest")
local Tools = require("pi.ui.chat.tools")

describe("subagent tool_ui", function()
    local manifest_tmp

    before_each(function()
        manifest_tmp = vim.fn.tempname() .. ".json"
        Manifest.path = function()
            return manifest_tmp
        end
    end)

    after_each(function()
        os.remove(manifest_tmp)
        Config.options.assistant_render = "grouped"
    end)

    it("resolves zh labels when title.lang is zh", function()
        Config.setup({ title = { lang = "zh" } })
        assert.are.equal("子·派发", SubToolUi.display_name("dispatch_subagents"))
    end)

    it("resolves en labels when title.lang is en", function()
        Config.setup({ title = { lang = "en" } })
        assert.are.equal("sub·dispatch", SubToolUi.display_name("dispatch_subagents"))
    end)

    it("uses manifest name for child targets", function()
        Manifest.upsert("child-1", {
            parent_id = "p",
            name = "auth-review",
            task_prompt = "t",
            config = {},
            status = "active",
            reported = false,
            created_at = "t",
            last_active_at = "t",
        })
        assert.are.equal("auth-review", SubToolUi.child_name("child-1"))
        assert.are.equal("auth-review", SubToolUi.item_label({ target = "child-1", message = "hi" }))
    end)

    it("truncates ids by default", function()
        Config.setup({ subagent = { show_full_ids = false } })
        local id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        assert.are.equal("…eeeeee", SubToolUi.short_id(id))
    end)

    it("dispatch is inline for a single item, block for a fan-out", function()
        assert.is_true(SubToolUi.dispatch_inline({ items = { { task = "x" } }, wait = true }))
        assert.is_true(SubToolUi.dispatch_inline({ items = { { task = "x" } }, wait = false }))
        assert.is_false(SubToolUi.dispatch_inline({ items = { { task = "x" }, { task = "y" } }, wait = true }))
        assert.is_false(SubToolUi.dispatch_inline({ items = { { task = "x" }, { task = "y" } }, wait = false }))
    end)

    it("formats completion reports in zh and en", function()
        Config.setup({ title = { lang = "zh" } })
        assert.are.equal("[子会话「w」已完成] done", SubToolUi.completion_report("w", "done"))
        Config.setup({ title = { lang = "en" } })
        assert.are.equal('[Sub-session "w" completed] done', SubToolUi.completion_report("w", "done"))
    end)

    it("resolve_lang does not error when title.lang is unset", function()
        Config.setup({ title = {} })
        assert.has_no.errors(function()
            SubToolUi.resolve_lang()
        end)
    end)

    it("resolves zh from LANG when title.lang is unset", function()
        local old = vim.fn.getenv("LANG")
        vim.fn.setenv("LANG", "zh_CN.UTF-8")
        Config.setup({ title = {} })
        assert.are.equal("zh", SubToolUi.resolve_lang())
        if old == vim.NIL then
            vim.fn.setenv("LANG", "")
        else
            vim.fn.setenv("LANG", old)
        end
    end)

    it("renders multi-item dispatch block in history without error", function()
        local History = require("pi.ui.chat.history")
        Config.setup({ title = {}, render = { engine = "builtin" }, assistant_render = "classic" })
        local h = History.new(991)
        assert.has_no.errors(function()
            h:on_tool_start("dispatch_subagents", "d-multi", {
                items = {
                    { ref = "a", task = "first task" },
                    { ref = "b", task = "second task" },
                },
                wait = false,
            })
        end)
        vim.wait(100)
        local lines = vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
        local header_found = false
        for _, line in ipairs(lines) do
            if line:find("派发", 1, true) or line:find("dispatch", 1, true) then
                header_found = true
                break
            end
        end
        assert.is_true(header_found, "dispatch block header should render")
        assert.is_true(#lines >= 3, "block mode should render item tree lines")
    end)

    it("renders dispatch block on_end when batch completes", function()
        local History = require("pi.ui.chat.history")
        Config.setup({ title = { lang = "zh" }, render = { engine = "builtin" }, assistant_render = "classic" })
        local h = History.new(993)
        h._blocks_expanded = true
        local args = {
            items = {
                { ref = "a", task = "first task" },
                { ref = "b", task = "second task" },
            },
            wait = false,
        }
        h:on_tool_start("dispatch_subagents", "d-end", args)
        vim.wait(100)
        local result = {
            content = {
                {
                    type = "text",
                    text = vim.json.encode({
                        status = "completed",
                        summary = { done = 2, total = 2 },
                        items = {
                            { ref = "a", status = "ok", task = "first task", output = "result a" },
                            { ref = "b", status = "ok", task = "second task", output = "result b" },
                        },
                    }),
                },
            },
        }
        assert.has_no.errors(function()
            h:on_tool_end("dispatch_subagents", "d-end", result, false)
        end)
        vim.wait(100)
        local lines = vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
        local text = table.concat(lines, "\n")
        -- The N tree rows are rewritten in place: no separate status line, no
        -- result list, no ok-output summary; body stays exactly N rows + footer.
        assert.is_nil(text:find("status:", 1, true), "no status: line in the body")
        assert.matches("✓", text)
        assert.is_nil(text:find("result a", 1, true), "ok rows must not print output summaries")
        assert.matches("first task", text)
        local tree_rows = 0
        for _, line in ipairs(lines) do
            if line:find("├─", 1, true) or line:find("└─", 1, true) then
                tree_rows = tree_rows + 1
            end
        end
        assert.are.equal(2, tree_rows, "body must hold exactly one row per item")
        -- header + 2 rows + blank footer line
        assert.are.equal(4, #lines)
    end)

    it("renders dispatch block on_end with multiline output without error", function()
        local History = require("pi.ui.chat.history")
        Config.setup({ title = { lang = "en" }, render = { engine = "builtin" } })
        local h = History.new(994)
        h._blocks_expanded = true
        h:on_tool_start("dispatch_subagents", "d-ml", {
            items = { { ref = "a", task = "task" }, { ref = "b", task = "task2" } },
            wait = false,
        })
        vim.wait(100)
        local result = {
            content = {
                {
                    type = "text",
                    text = vim.json.encode({
                        status = "partial",
                        summary = { done = 1, total = 2 },
                        items = {
                            { ref = "a", status = "ok", output = "line1\nline2\nline3" },
                            { ref = "b", status = "failed", error = "boom\nstack\ntrace" },
                        },
                    }),
                },
            },
        }
        assert.has_no.errors(function()
            h:on_tool_end("dispatch_subagents", "d-ml", result, false)
        end)
        vim.wait(100)
        local text = table.concat(vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false), "\n")
        -- ok rows carry no output summary; the failed row keeps a flattened,
        -- 80-char-capped excerpt of its error.
        assert.is_nil(text:find("line1 line2", 1, true), "ok rows must not print output summaries")
        assert.matches("boom stack trace", text, nil, true)
    end)

    it("renderer uses dynamic inline for dispatch", function()
        local renderer = Tools.get_renderer("dispatch_subagents")
        assert.is_true(Tools.is_inline(renderer, { items = { { task = "a" } }, wait = true }))
        assert.is_true(Tools.is_inline(renderer, { items = { { task = "a" } }, wait = false }))
        assert.is_false(Tools.is_inline(renderer, { items = { { task = "a" }, { task = "b" } }, wait = true }))
    end)

    describe("item_config_label and dispatch rendering with model and thinking_level", function()
        it("returns nil when neither model nor thinking_level is present", function()
            assert.is_nil(SubToolUi.item_config_label({ task = "just task" }))
            assert.is_nil(SubToolUi.item_config_label(nil))
        end)

        it("formats model with table id", function()
            local label = SubToolUi.item_config_label({
                task = "test",
                model = { provider = "anthropic", id = "claude-3-7-sonnet" },
            })
            assert.are.equal("claude-3-7-sonnet", label)
        end)

        it("formats model with string id", function()
            local label = SubToolUi.item_config_label({
                task = "test",
                model = "gpt-4o",
            })
            assert.are.equal("gpt-4o", label)
        end)

        it("formats thinking_level alone", function()
            local label = SubToolUi.item_config_label({
                task = "test",
                thinking_level = "high",
            })
            assert.are.equal("think: high", label)
        end)

        it("supports think_level alias", function()
            local label = SubToolUi.item_config_label({
                task = "test",
                think_level = "low",
            })
            assert.are.equal("think: low", label)
        end)

        it("formats both model and thinking_level", function()
            local label = SubToolUi.item_config_label({
                task = "test",
                model = { provider = "anthropic", id = "claude-3-7-sonnet" },
                thinking_level = "high",
            })
            assert.are.equal("claude-3-7-sonnet · think: high", label)
        end)

        it("falls back to manifest config for target subagents", function()
            Manifest.upsert("child-cfg", {
                parent_id = "p",
                name = "worker-1",
                task_prompt = "t",
                config = {
                    model = { provider = "anthropic", id = "claude-3-5-haiku" },
                    thinking_level = "medium",
                },
                status = "active",
                reported = false,
                created_at = "t",
                last_active_at = "t",
            })
            local label = SubToolUi.item_config_label({
                target = "child-cfg",
                message = "continue work",
            })
            assert.are.equal("claude-3-5-haiku · think: medium", label)
        end)

        it("keeps the header detail free of item detail for a single item", function()
            -- A single item is rendered inline (dispatch_inline), so the block
            -- header never names it: the name belongs on the row, once.
            assert.is_nil(SubToolUi.dispatch_header_detail({
                items = {
                    {
                        task = "analyze",
                        name = "analyzer",
                        model = { provider = "anthropic", id = "claude-3-7-sonnet" },
                        thinking_level = "high",
                    },
                },
            }))
        end)

        it("keeps the item config on the status rows once the marks land", function()
            local args = {
                items = {
                    { task = "first task", name = "task-one", model = "gpt-4o", thinking_level = "high" },
                    { task = "second task", name = "task-two" },
                },
                wait = false,
            }
            local details = {
                status = "completed",
                items = {
                    { status = "ok", task = "first task", name = "task-one" },
                    { status = "ok", task = "second task", name = "task-two" },
                },
            }
            local rows = SubToolUi.dispatch_rows(args, details)
            -- The running-phase tree shows it, so the final row must not lose it.
            assert.are.equal("task-one (gpt-4o · think: high)", rows[1].label)
            assert.are.equal("task-two", rows[2].label)
        end)

        it("inline_text includes model and thinking level for single item", function()
            local renderer = Tools.get_renderer("dispatch_subagents")
            local text = renderer.inline_text(nil, {
                items = {
                    {
                        task = "single task",
                        name = "worker-single",
                        model = { provider = "openai", id = "gpt-4o" },
                        thinking_level = "off",
                    },
                },
                wait = true,
            })
            assert.are.equal("worker-single (gpt-4o · think: off)", text)
        end)

        it("renders model and thinking level in multi-item dispatch block lines", function()
            local History = require("pi.ui.chat.history")
            Config.setup({ title = { lang = "zh" }, render = { engine = "builtin" }, assistant_render = "classic" })
            local h = History.new(995)
            h:on_tool_start("dispatch_subagents", "d-cfg-test", {
                items = {
                    {
                        ref = "t1",
                        name = "task-one",
                        task = "first task",
                        model = { provider = "anthropic", id = "claude-3-7-sonnet" },
                        thinking_level = "high",
                    },
                    {
                        ref = "t2",
                        name = "task-two",
                        task = "second task",
                        model = "gpt-4o",
                    },
                    {
                        ref = "t3",
                        name = "task-three",
                        task = "third task",
                    },
                },
                wait = false,
            })
            vim.wait(100)
            local lines = vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
            local t1_found, t2_found, t3_found = false, false, false
            for _, line in ipairs(lines) do
                if line:find("task-one", 1, true) and line:find("claude-3-7-sonnet · think: high", 1, true) then
                    t1_found = true
                end
                if line:find("task-two", 1, true) and line:find("(gpt-4o)", 1, true) then
                    t2_found = true
                end
                if line:find("task-three", 1, true) and not line:find("%(") then
                    t3_found = true
                end
            end
            assert.is_true(t1_found, "line for t1 should include model and thinking level")
            assert.is_true(t2_found, "line for t2 should include model alone")
            assert.is_true(t3_found, "line for t3 without config should not have parenthesis")
            -- The item `ref` is a model-side correlation id and is never drawn.
            for _, line in ipairs(lines) do
                assert.is_nil(line:find("[t1]", 1, true), "refs must not render: " .. line)
                assert.is_nil(line:find("[t2]", 1, true), "refs must not render: " .. line)
            end
        end)
    end)
end)
