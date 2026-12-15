-- Unit tests for the sub-agent system-prompt injection:
-- 1. pi.cli wiring: parents get extensions/subagent.ts, children get
--    extensions/subagent-child.ts, subagent.enabled = false injects neither.
-- 2. Static assertions on both extension sources: byte-constant note
--    constants (prompt-cache friendly) appended via before_agent_start.

local Cli = require("pi.cli")
local Config = require("pi.config")

local function repo_root()
    return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
end

---@param cmd string[]
---@param pattern string Lua pattern matched against each --extension path
---@return boolean
local function has_extension(cmd, pattern)
    for i, part in ipairs(cmd) do
        if part == "--extension" and type(cmd[i + 1]) == "string" and cmd[i + 1]:match(pattern) then
            return true
        end
    end
    return false
end

-- "subagent%.ts$" never matches "subagent-child.ts" (anchored at the end).
local PARENT_EXT = "subagent%.ts$"
local CHILD_EXT = "subagent%-child%.ts$"

describe("pi.cli sub-agent extension injection", function()
    after_each(function()
        Config.setup({})
    end)

    it("parent sessions get subagent.ts but not subagent-child.ts", function()
        local cmd = Cli.command()
        assert.is_true(has_extension(cmd, PARENT_EXT), "expected --extension <plugin>/extensions/subagent.ts")
        assert.is_false(has_extension(cmd, CHILD_EXT), "parent must not load subagent-child.ts")
    end)

    it("explicit parent (subagent = true) behaves like the default", function()
        local cmd = Cli.command({ subagent = true })
        assert.is_true(has_extension(cmd, PARENT_EXT))
        assert.is_false(has_extension(cmd, CHILD_EXT))
    end)

    it("child sessions (subagent = false) get subagent-child.ts but not subagent.ts", function()
        local cmd = Cli.command({ subagent = false })
        assert.is_true(has_extension(cmd, CHILD_EXT), "expected --extension <plugin>/extensions/subagent-child.ts")
        assert.is_false(has_extension(cmd, PARENT_EXT), "child must not load subagent.ts")
    end)

    it("subagent.enabled = false injects neither extension", function()
        Config.setup({ subagent = { enabled = false } })
        local parent = Cli.command()
        local child = Cli.command({ subagent = false })
        assert.is_false(has_extension(parent, PARENT_EXT))
        assert.is_false(has_extension(parent, CHILD_EXT))
        assert.is_false(has_extension(child, PARENT_EXT))
        assert.is_false(has_extension(child, CHILD_EXT))
    end)
end)

describe("extensions/subagent.ts orchestrator note", function()
    local content

    before_each(function()
        local path = repo_root() .. "/extensions/subagent.ts"
        local file = io.open(path, "r")
        assert.is_not_nil(file, "subagent.ts must exist at: " .. path)
        content = file:read("*a")
        file:close()
    end)

    it("defines a static ORCHESTRATOR_NOTE string array", function()
        local note = content:match("const ORCHESTRATOR_NOTE%s*=%s*%[(.-)%]%.join")
        assert.is_not_nil(note, "ORCHESTRATOR_NOTE must be a [...].join(...) constant")
        assert.is_nil(note:find("${", 1, true), "ORCHESTRATOR_NOTE must not use template interpolation")
        assert.is_nil(note:find("`", 1, true), "ORCHESTRATOR_NOTE must not use template literals")
    end)

    it("appends the note to event.systemPrompt in before_agent_start", function()
        -- Anchor on the pi.on registration (the file header also mentions
        -- the hook name); capture up to the hook's closing "});".
        local hook = content:match('pi%.on%("before_agent_start"(.-)%}%)%;')
        assert.is_not_nil(hook, "subagent.ts must register a before_agent_start hook")
        assert.is_truthy(hook:match("systemPrompt"), "handler must return systemPrompt")
        assert.is_truthy(hook:match("event%.systemPrompt"), "handler must append to event.systemPrompt")
        assert.is_truthy(hook:match("ORCHESTRATOR_NOTE"), "handler must append ORCHESTRATOR_NOTE")
    end)

    it("note covers the delegation policy", function()
        assert.is_truthy(content:match("may spawn subagents"), "note must state that subagents may be spawned")
        assert.is_truthy(
            content:match("parallelizable, modular, or context%-heavy work"),
            "note must name the work worth delegating"
        )
        assert.is_truthy(content:match("exclusive files"), "note must require exclusive files per subagent")
        assert.is_truthy(content:match("acceptance criteria"), "note must require acceptance criteria per subagent")
        assert.is_truthy(content:match("concise reports"), "note must require concise reports per subagent")
    end)

    it("note tells the model to batch independent delegations and keep scopes disjoint", function()
        local note = assert(content:match("const ORCHESTRATOR_NOTE%s*=%s*%[(.-)%]%.join"))
        assert.is_truthy(note:match("dispatch_subagents batch"), "note must batch independent delegations")
        assert.is_truthy(note:match("items run in parallel"), "note must state batch items run in parallel")
        assert.is_truthy(note:match("file scopes disjoint"), "note must require disjoint file scopes")
    end)

    it("note frames delegation as a two-sided tradeoff resolved by coordination cost", function()
        -- Both directions must be named so the model weighs the decision per
        -- task instead of defaulting either way; the tie-breaker is the
        -- coordination cost, not a blanket imperative.
        assert.is_truthy(content:match("Use them for"), "note must state when to spawn subagents")
        assert.is_truthy(content:match("Avoid them for"), "note must state when not to spawn subagents")
        assert.is_truthy(
            content:match("Spawn only when coordination cost beats doing it yourself"),
            "note must state the coordination-cost tie-breaker"
        )
    end)

    it("note keeps model/thinking heuristics out of the note (single source of truth)", function()
        -- The heuristics live in the field descriptions, where the model
        -- actually decides; a copy in the note would drift (see the
        -- ORCHESTRATOR_NOTE block comment). Guard both directions.
        local note = content:match("const ORCHESTRATOR_NOTE%s*=%s*%[(.-)%]%.join")
        assert.is_not_nil(note)
        assert.is_nil(note:find("cheaper/faster", 1, true), "note must not duplicate the model heuristic")
        assert.is_nil(note:find("mechanical", 1, true), "note must not duplicate the task-tier heuristic")
        assert.is_truthy(
            content:match("cheaper/faster model"),
            "ModelRefSchema description must carry the downgrade heuristic"
        )
        assert.is_truthy(
            content:match("strongest available model"),
            "ModelRefSchema description must carry the upgrade heuristic"
        )
        assert.is_truthy(
            content:match("Pair it with the model choice"),
            "thinking_level description must carry the pairing heuristic"
        )
    end)

    it("describes the dispatch item name field so models actually fill it", function()
        -- The schema description is the only place a model learns the field
        -- exists; an undescribed optional field is what let names go missing.
        assert.is_truthy(content:match("name:%s*Type%.Optional%("), "dispatch item name must stay an optional field")
        assert.is_truthy(
            content:match("Short 2%-5 word label"),
            "the dispatch item name field needs a description explaining the label it produces"
        )
    end)
end)

describe("extensions/subagent.ts Available tools snippets", function()
    --- Every tool the parent Agent can call. Keep in sync with registerTool().
    local TOOLS = {
        "list_subagents",
        "read_subagent",
        "dispatch_subagents",
        "poll_subagents",
        "wait_subagents",
        "list_batches",
        "stop_subagents",
    }

    local content

    before_each(function()
        local path = repo_root() .. "/extensions/subagent.ts"
        local file = io.open(path, "r")
        assert.is_not_nil(file, "subagent.ts must exist at: " .. path)
        content = file:read("*a")
        file:close()
    end)

    --- The registerTool block for one tool, up to its execute() body.
    ---@param tool string
    ---@return string?
    local function tool_block(tool)
        return content:match('name: "' .. tool .. '",(.-)async execute')
    end

    -- pi's buildSystemPrompt builds "Available tools" from toolSnippets[name]
    -- (visibleTools = tools.filter((name) => !!toolSnippets[name])), so a
    -- registered custom tool WITHOUT a promptSnippet is omitted from that list
    -- entirely and models that discover tools by reading it never see it.
    it("every registered tool declares a non-empty promptSnippet", function()
        for _, tool in ipairs(TOOLS) do
            local block = tool_block(tool)
            assert.is_not_nil(block, "subagent.ts must registerTool " .. tool)
            local snippet = block:match('promptSnippet: "(.-)"')
            assert.is_not_nil(snippet, tool .. " must declare a promptSnippet or pi hides it from Available tools")
            assert.is_true(#snippet > 0, tool .. " promptSnippet must not be empty")
        end
    end)

    it("promptSnippets are static one-liners", function()
        for _, tool in ipairs(TOOLS) do
            local snippet = assert(tool_block(tool)):match('promptSnippet: "(.-)"')
            assert.is_nil(snippet:find("${", 1, true), tool .. " promptSnippet must not interpolate")
            assert.is_nil(snippet:find("\\n", 1, true), tool .. " promptSnippet must stay one line")
            assert.is_true(#snippet <= 120, tool .. " promptSnippet should stay a short one-liner")
        end
    end)

    it("documents why promptSnippet is required", function()
        assert.is_truthy(
            content:match("Available tools"),
            "the header comment must explain the Available tools requirement"
        )
    end)
end)

-- The description must describe the TS projectTail that actually runs, not the
-- host-side projection in lua/pi/subsessions/read.lua (which has no callers).
-- An earlier draft did describe the dead Lua renderer, claiming non-message
-- entries become 'thinking collapsed' / 'tool result: ok|failed' lines and that
-- tool output is omitted — both untrue of projectTail.
describe("extensions/subagent.ts read_subagent projection description", function()
    local desc

    before_each(function()
        local file = assert(io.open(repo_root() .. "/extensions/subagent.ts", "r"))
        local content = file:read("*a")
        file:close()
        local block = assert(content:match('name: "read_subagent",(.-)async execute'))
        desc = assert(block:match('description:%s*"(.-)",'))
    end)

    it("does not claim the dead Lua renderer's collapsed lines", function()
        for _, wrong in ipairs({ "thinking collapsed", "tool output is not included", "tool (call)" }) do
            assert.is_nil(desc:find(wrong, 1, true), "read_subagent must not claim: " .. wrong)
        end
    end)

    it("names the real projection rules", function()
        assert.is_truthy(desc:find("(entry)", 1, true), "must mention the fallback (entry) line")
        assert.is_truthy(desc:find("500", 1, true), "must state the 500-character content cut")
        assert.is_truthy(desc:find("message.role", 1, true), "must state the message.role condition")
        assert.is_truthy(desc:find("session file not found", 1, true), "must state the unknown-id error")
    end)
end)

describe("extensions/subagent-child.ts worker note", function()
    local content

    before_each(function()
        local path = repo_root() .. "/extensions/subagent-child.ts"
        local file = io.open(path, "r")
        assert.is_not_nil(file, "subagent-child.ts must exist at: " .. path)
        content = file:read("*a")
        file:close()
    end)

    it("defines a static WORKER_NOTE string array", function()
        local note = content:match("const WORKER_NOTE%s*=%s*%[(.-)%]%.join")
        assert.is_not_nil(note, "WORKER_NOTE must be a [...].join(...) constant")
        assert.is_nil(note:find("${", 1, true), "WORKER_NOTE must not use template interpolation")
        assert.is_nil(note:find("`", 1, true), "WORKER_NOTE must not use template literals")
    end)

    it("appends the note to event.systemPrompt in before_agent_start", function()
        -- Anchor on the pi.on registration (the file header also mentions
        -- the hook name); capture up to the hook's closing "});".
        local hook = content:match('pi%.on%("before_agent_start"(.-)%}%)%;')
        assert.is_not_nil(hook, "subagent-child.ts must register a before_agent_start hook")
        assert.is_truthy(hook:match("systemPrompt"), "handler must return systemPrompt")
        assert.is_truthy(hook:match("event%.systemPrompt"), "handler must append to event.systemPrompt")
        assert.is_truthy(hook:match("WORKER_NOTE"), "handler must append WORKER_NOTE")
    end)

    it("note declares the worker contract", function()
        assert.is_truthy(content:match("no interactive user"), "note must declare there is no interactive user")
        assert.is_truthy(content:match("final report"), "note must declare the last message is the final report")
        assert.is_truthy(content:match("Never ask for clarification"), "note must forbid asking questions")
        assert.is_truthy(content:match("strictly within the given task"), "note must enforce strict task scope")
        assert.is_truthy(content:match("cannot spawn or manage sub%-agents"), "note must forbid nested sub-agents")
    end)
end)
