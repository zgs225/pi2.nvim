-- Headless e2e: multi-item dispatch_subagents renders in history without crashing.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/subagent_dispatch_render_e2e.lua

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Manifest = require("pi.subsessions.manifest")
local SubToolUi = require("pi.subsessions.tool_ui")

local manifest_tmp = vim.fn.tempname() .. "-e2e-manifest.json"
Manifest.path = function()
    return manifest_tmp
end

Config.setup({ title = {}, render = { engine = "builtin" }, assistant_render = "classic" })

local old_lang = vim.fn.getenv("LANG")
vim.fn.setenv("LANG", "zh_CN.UTF-8")

local ok, err = pcall(function()
    assert(SubToolUi.resolve_lang() == "zh", "expected zh from LANG")

    Manifest.upsert("child-a", {
        parent_id = "parent",
        name = "review-auth",
        task_prompt = "t",
        config = {},
        status = "active",
        reported = false,
        created_at = "t",
        last_active_at = "t",
    })

    local h = History.new(992)
    h:on_tool_start("dispatch_subagents", "e2e-dispatch", {
        items = {
            { ref = "spawn", task = "explore codebase" },
            { ref = "msg", target = "child-a", message = "summarize" },
        },
        wait = false,
    })

    vim.wait(200, function()
        local lines = vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
        for _, line in ipairs(lines) do
            if line:find("子·派发", 1, true) then
                return true
            end
        end
        return false
    end, 20)

    local lines = vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
    local header, tree, header_row = false, 0, nil
    for i, line in ipairs(lines) do
        if line:find("子·派发", 1, true) then
            header = true
            header_row = i - 1
        end
        if line:find("├─", 1, true) or line:find("└─", 1, true) then
            tree = tree + 1
        end
    end

    assert(header, "expected localized dispatch header")
    assert(header_row, "expected the block header row")
    -- Gap B regression guard: the block header carries the item count and
    -- nothing else — the body names every item, and the spawn/reuse breakdown
    -- is a distinction the rows already make.
    local header_line = vim.api.nvim_buf_get_lines(h:buf(), header_row, header_row + 1, false)[1] or ""
    assert(
        header_line:find("2 项", 1, true),
        "expected the block header to carry the item count, got: " .. header_line
    )
    assert(
        not header_line:find("新建", 1, true),
        "expected no spawn/reuse breakdown on the header, got: " .. header_line
    )
    assert(tree >= 2, "expected item tree lines, got " .. tree)

    local result = {
        content = {
            {
                type = "text",
                text = vim.json.encode({
                    status = "completed",
                    summary = { done = 2, total = 2 },
                    items = {
                        { ref = "spawn", status = "ok", task = "explore codebase", output = "explored" },
                        { ref = "msg", status = "ok", target = "child-a", output = "summarized" },
                    },
                }),
            },
        },
    }
    h:on_tool_end("dispatch_subagents", "e2e-dispatch", result, false)

    local joined = ""
    vim.wait(1000, function()
        joined = table.concat(vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false), "\n")
        local _, mark_count = joined:gsub("✓", "")
        return mark_count >= 2
    end, 20)

    assert(joined:find("✓", 1, true), "expected completion marks")
    -- The on_start tree is rewritten in place: no separate status: line and no
    -- per-item result list survive on_tool_end.
    assert(not joined:find("status:", 1, true), "expected no status: line in the body")
    assert(not joined:find("explored", 1, true), "expected no ok-output summary")

    -- The block must stay fully expanded after on_tool_end: the item tree
    -- lines drawn on_start are still present and no collapse summary markers
    -- ("+N lines") were substituted for the fan-out content.
    local tree_after = 0
    for _, line in ipairs(vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)) do
        if line:find("├─", 1, true) or line:find("└─", 1, true) then
            tree_after = tree_after + 1
        end
    end
    assert(tree_after >= 2, "expected item tree lines to survive on_tool_end, got " .. tree_after)
    assert(not joined:match("%+%d+ lines"), 'expected no collapse summary markers ("+N lines") after on_tool_end')

    -- Gap A regression guard: the batch status summary rides the header as
    -- inline virtual text (the body draws no `status:` line): zh terminal
    -- form here is "2/2 已完成".
    local nsn = vim.api.nvim_create_namespace("pi-chat")
    local status_virt
    vim.wait(500, function()
        for _, m in
            ipairs(
                vim.api.nvim_buf_get_extmarks(h:buf(), nsn, { header_row, 0 }, { header_row, -1 }, { details = true })
            )
        do
            if type(m[4].virt_text) == "table" then
                for _, chunk in ipairs(m[4].virt_text) do
                    if tostring(chunk[1]):find("2/2", 1, true) then
                        status_virt = chunk[1]
                        return true
                    end
                end
            end
        end
        return false
    end, 20)
    assert(status_virt, "expected the batch status virtual text on the block header")
end)

if old_lang == vim.NIL then
    vim.fn.setenv("LANG", "")
else
    vim.fn.setenv("LANG", old_lang)
end
os.remove(manifest_tmp)

if not ok then
    io.stderr:write("subagent_dispatch_render_e2e: FAIL\n" .. tostring(err) .. "\n")
    vim.cmd("cq 1")
end

print("subagent_dispatch_render_e2e: OK")
vim.cmd("cq 0")
