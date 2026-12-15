-- Contract for the bundled parallel-tool guidance extension:
-- 1. `Cli.command` injects it into every RPC process (parent and child).
-- 2. The extension source adds a byte-constant guideline through pi's
--    structured `systemPromptOptions.promptGuidelines` rather than replacing
--    the system prompt, with both the positive nudge and the serial boundary.

local Cli = require("pi.cli")
local Config = require("pi.config")

local function repo_root()
    return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
end

---@param cmd string[]
---@param path string
---@return boolean
local function has_extension(cmd, path)
    for index = 1, #cmd - 1 do
        if cmd[index] == "--extension" and cmd[index + 1] == path then
            return true
        end
    end
    return false
end

describe("parallel_tools extension injection", function()
    before_each(function()
        Config.setup({})
    end)

    after_each(function()
        Config.setup({})
    end)

    it("resolves an existing absolute extension path", function()
        local path = Cli.parallel_tools_extension_path()
        assert.is_true(vim.startswith(path, "/"))
        assert.is_truthy(path:match("/extensions/parallel%-tools%.ts$"))
        assert.equals(1, vim.fn.filereadable(path))
    end)

    it("injects the extension into parent and child commands", function()
        local path = Cli.parallel_tools_extension_path()
        assert.is_true(has_extension(Cli.command(), path))
        assert.is_true(has_extension(Cli.command({ subagent = false }), path))
    end)

    it("stays loaded when unrelated bundled extensions are disabled", function()
        Config.setup({
            subagent = { enabled = false },
            todo = { enabled = false },
            search_tools = { enabled = false },
        })
        assert.is_true(has_extension(Cli.command(), Cli.parallel_tools_extension_path()))
    end)
end)

describe("extensions/parallel-tools.ts prompt contract", function()
    local content

    before_each(function()
        local path = repo_root() .. "/extensions/parallel-tools.ts"
        local file = assert(io.open(path, "r"))
        content = file:read("*a")
        file:close()
    end)

    it("defines a static guideline without interpolation", function()
        local guideline = content:match("const PARALLEL_GUIDELINE%s*=%s*%[(.-)%]%.join")
        assert.is_not_nil(guideline, "PARALLEL_GUIDELINE must be a [...] .join(...) constant")
        assert.is_nil(guideline:find("${", 1, true), "guideline must not interpolate")
        assert.is_nil(guideline:find("`", 1, true), "guideline must not use template literals")
    end)

    it("adds the guideline through systemPromptOptions.promptGuidelines", function()
        local hook = content:match('pi%.on%("before_agent_start"(.-)%}%)%;')
        assert.is_not_nil(hook, "must register a before_agent_start hook")
        assert.is_truthy(hook:match("systemPromptOptions"), "hook must use structured prompt options")
        assert.is_truthy(hook:match("promptGuidelines"), "hook must target promptGuidelines")
        assert.is_truthy(
            hook:match("options%.promptGuidelines%s*="),
            "hook must assign the guideline into promptGuidelines"
        )
        assert.is_truthy(hook:match("includes%(PARALLEL_GUIDELINE%)"), "hook must avoid duplicating the bullet")
    end)

    it("pairs the parallel nudge with the serial boundary", function()
        local guideline = assert(content:match("const PARALLEL_GUIDELINE%s*=%s*%[(.-)%]%.join"))
        assert.is_truthy(guideline:match("independent calls"))
        assert.is_truthy(guideline:match("one assistant message"))
        assert.is_truthy(guideline:match("concurrently"))
        assert.is_truthy(guideline:match("depend on another call"))
        assert.is_truthy(guideline:match("edits, writes, and stateful bash commands sequential"))
    end)
end)
