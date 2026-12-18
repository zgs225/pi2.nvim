-- Contract for the bundled progress-update extension:
-- 1. `Cli.command` injects it into parent RPC processes only (parent-only gate
--    like ask.ts, unconditional — no config switch), and never into children.
-- 2. The production extension order keeps structured prompt-modification
--    extensions (search-tools, parallel-tools, progress-updates) ahead of the
--    force-systemPrompt ones (vision, todo, subagent/child), because pi v1.10
--    drops later handlers' `systemPromptOptions` changes after a handler
--    returns `{ systemPrompt }`. `bg-tasks` stays ahead of `search-tools`.
-- 3. Static source contract of `extensions/progress-updates-core.ts` and
--    `extensions/progress-updates.ts`: fixed constants, byte-constant L1
--    guideline, transient L2 reminder via `context_with_system` (never
--    `context`), no file/env reads.

local Cli = require("pi.cli")
local Config = require("pi.config")

local function repo_root()
    return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
end

--- Index of `--extension <path>` in `cmd`, or nil.
---@param cmd string[]
---@param path string
---@return integer?
local function extension_index(cmd, path)
    for index = 1, #cmd - 1 do
        if cmd[index] == "--extension" and cmd[index + 1] == path then
            return index
        end
    end
    return nil
end

---@param cmd string[]
---@param path string
---@return boolean
local function has_extension(cmd, path)
    return extension_index(cmd, path) ~= nil
end

--- Read an extension source file, failing with the path in the message.
---@param name string
---@return string
local function read_extension(name)
    local path = repo_root() .. "/extensions/" .. name
    local file, err = io.open(path, "r")
    assert.is_not_nil(file, "cannot read " .. path .. ": " .. tostring(err))
    local content = file:read("*a")
    file:close()
    return content
end

describe("progress_updates extension injection", function()
    before_each(function()
        Config.setup({})
    end)

    after_each(function()
        Config.setup({})
    end)

    it("resolves an existing absolute extension path", function()
        local path = Cli.progress_updates_extension_path()
        assert.is_true(vim.startswith(path, "/"))
        assert.is_truthy(path:match("/extensions/progress%-updates%.ts$"))
        assert.equals(1, vim.fn.filereadable(path))
    end)

    it("injects the extension into parent commands only", function()
        local path = Cli.progress_updates_extension_path()
        assert.is_true(has_extension(Cli.command(), path))
        assert.is_true(has_extension(Cli.command({ subagent = true }), path))
        assert.is_false(has_extension(Cli.command({ subagent = false }), path))
    end)

    it("stays loaded when unrelated bundled extensions are disabled", function()
        Config.setup({
            subagent = { enabled = false },
            todo = { enabled = false },
            search_tools = { enabled = false },
        })
        local cmd = Cli.command()
        assert.is_true(has_extension(cmd, Cli.progress_updates_extension_path()))
        assert.is_true(has_extension(cmd, Cli.parallel_tools_extension_path()))
        assert.is_true(has_extension(cmd, Cli.bg_tasks_extension_path()))
    end)
end)

describe("extension injection order", function()
    before_each(function()
        Config.setup({})
    end)

    after_each(function()
        Config.setup({})
    end)

    it("keeps bg-tasks ahead of search-tools", function()
        local cmd = Cli.command()
        local bg = extension_index(cmd, Cli.bg_tasks_extension_path())
        local search = extension_index(cmd, Cli.search_tools_extension_path())
        assert.is_not_nil(bg, "bg-tasks must be injected")
        assert.is_not_nil(search, "search-tools must be injected by default")
        assert.is_true(bg < search, "bg-tasks must precede search-tools")
    end)

    it("injects structured prompt modifiers before force-systemPrompt extensions", function()
        local cmd = Cli.command()
        local structured = {
            { "search-tools", Cli.search_tools_extension_path() },
            { "parallel-tools", Cli.parallel_tools_extension_path() },
            { "progress-updates", Cli.progress_updates_extension_path() },
        }
        local forced = {
            { "vision", Cli.vision_extension_path() },
            { "todo", Cli.todo_extension_path() },
            { "subagent", Cli.subagent_extension_path() },
        }
        for _, modifier in ipairs(structured) do
            local modifier_index = extension_index(cmd, modifier[2])
            assert.is_not_nil(modifier_index, modifier[1] .. " must be injected")
            for _, force in ipairs(forced) do
                local force_index = extension_index(cmd, force[2])
                assert.is_not_nil(force_index, force[1] .. " must be injected")
                assert.is_true(
                    modifier_index < force_index,
                    string.format("%s (%d) must precede %s (%d)", modifier[1], modifier_index, force[1], force_index)
                )
            end
        end
    end)
end)

describe("extensions/progress-updates*.ts prompt contract", function()
    local core
    local extension
    local combined

    before_each(function()
        core = read_extension("progress-updates-core.ts")
        extension = read_extension("progress-updates.ts")
        combined = core .. "\n" .. extension
    end)

    it("pins the fixed thresholds in the core module", function()
        assert.is_truthy(core:match("AFTER_TOOL_CALLS%s*=%s*5"), "AFTER_TOOL_CALLS must be 5")
        assert.is_truthy(core:match("AFTER_SECONDS%s*=%s*120"), "AFTER_SECONDS must be 120")
        assert.is_truthy(core:match("MIN_CALLS_FOR_TIME%s*=%s*2"), "MIN_CALLS_FOR_TIME must be 2")
        assert.is_truthy(core:match("MAX_CONSECUTIVE_NUDGES%s*=%s*3"), "MAX_CONSECUTIVE_NUDGES must be 3")
    end)

    it("defines PROGRESS_GUIDELINE as a static [...] .join(...) constant", function()
        local guideline = combined:match("const PROGRESS_GUIDELINE%s*=%s*%[(.-)%]%.join")
        assert.is_not_nil(guideline, "PROGRESS_GUIDELINE must be a [...] .join(...) constant")
        assert.is_nil(guideline:find("${", 1, true), "guideline must not interpolate")
        assert.is_nil(guideline:find("`", 1, true), "guideline must not use template literals")
        assert.is_truthy(guideline:match("collapsed summary of consecutive tool calls"))
        assert.is_truthy(guideline:match("one%-sentence progress update"))
        assert.is_truthy(guideline:match("never end your turn to wait"))
        assert.is_truthy(guideline:match("final answer self%-contained"))
    end)

    it("defines PROGRESS_REMINDER with the [progress] prefix and key phrases", function()
        local reminder = combined:match("const PROGRESS_REMINDER%s*=%s*%[(.-)%]%.join")
            or combined:match("const PROGRESS_REMINDER%s*=%s*([^\n]+)")
        assert.is_not_nil(reminder, "PROGRESS_REMINDER must be defined")
        assert.is_truthy(reminder:match("%[progress%]"), "reminder must start with [progress]")
        assert.is_truthy(reminder:match("Write one short sentence"))
        assert.is_truthy(reminder:match("next tool call in the same assistant message"))
    end)

    it("adds the L1 guideline via systemPromptOptions.promptGuidelines in before_agent_start", function()
        local start = extension:find('pi.on("before_agent_start"', 1, true)
        assert.is_not_nil(start, "must register a before_agent_start hook")
        local context_start = extension:find('pi.on("context_with_system"', 1, true) or (#extension + 1)
        local hook = extension:sub(start, context_start - 1)
        assert.is_truthy(hook:match("systemPromptOptions"), "hook must use structured prompt options")
        assert.is_truthy(hook:match("promptGuidelines"), "hook must target promptGuidelines")
        assert.is_truthy(hook:match("includes%(PROGRESS_GUIDELINE%)"), "hook must be idempotent")
    end)

    it("uses context_with_system (never context) for the L2 reminder", function()
        assert.is_truthy(extension:find('pi.on("context_with_system"', 1, true), "must register context_with_system")
        assert.is_nil(extension:find('pi.on("context"', 1, true), "must never register the context hook")
        assert.is_truthy(extension:match('role:%s*"user"'), "reminder must be a user message")
    end)

    it("reads no files and no environment variables", function()
        for name, source in pairs({ ["progress-updates-core.ts"] = core, ["progress-updates.ts"] = extension }) do
            assert.is_nil(source:find("readFileSync", 1, true), name .. " must not read files")
            assert.is_nil(source:find("process.env", 1, true), name .. " must not read env vars")
            assert.is_nil(source:find("node:fs", 1, true), name .. " must not import node:fs")
            assert.is_nil(source:find("node:process", 1, true), name .. " must not import node:process")
        end
    end)

    it("ignores other extensions' synthetic user-role notes and resets on session events", function()
        assert.is_truthy(core:find("INJECTED_USER_NOTE_PREFIXES", 1, true))
        for _, marker in ipairs({
            "[todo]",
            "[SYSTEM NOTIFICATION - NOT USER INPUT]",
            "[pi2 state]",
            "[progress]",
        }) do
            assert.is_truthy(core:find(marker, 1, true), "core must ignore the synthetic note prefix " .. marker)
        end
        assert.is_truthy(extension:find('pi.on("session_start"', 1, true), "must reset state on session_start")
        assert.is_truthy(extension:find('pi.on("session_tree"', 1, true), "must reset state on session_tree")
    end)
end)
