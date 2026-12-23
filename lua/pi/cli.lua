--- pi CLI command construction.

local M = {}

local Compat = require("pi.compat")
local Config = require("pi.config")
local Notify = require("pi.notify")

---@type table<string, true>
local warned = {}

-- Flags that only exist from a given pi version onward. Passing an unknown
-- flag makes pi exit with an "unknown option" error before RPC starts, so a
-- gated flag is stripped (with a one-time warning) when the probed binary is
-- older than the floor.
--
--   --no-mcp  — added in pi 1.0.4 (single-run MCP disable; see CHANGELOG).
---@type table<string, string>
local GATED_ARGS = {
    ["--no-mcp"] = "1.0.4",
}

---@type table<string, true>
local warned_gated = {}

---@type boolean
local warned_version_unknown = false

---@type boolean
local warned_provider = false

---@type boolean
local warned_tools_override = false

---@type string?
local cached_version = nil

---@type boolean
local version_probed = false

---@type table<string, integer>
local filtered_flags = {
    ["--print"] = 1,
    ["-p"] = 1,
    ["--export"] = 2,
    ["--list-models"] = 1,
    ["--help"] = 0,
    ["-h"] = 0,
    ["--version"] = 0,
    ["-v"] = 0,
}

---@param arg string
local function warn_filtered(arg)
    if warned[arg] then
        return
    end
    warned[arg] = true
    Notify.warn("Ignoring conflicting pi CLI arg: " .. arg)
end

---@param args string[]
---@param index integer
---@param max_count integer
---@return integer
local function skip_optional_values(args, index, max_count)
    local next_index = index
    for _ = 1, max_count do
        local value = args[next_index]
        if type(value) ~= "string" or value:sub(1, 1) == "-" then
            break
        end
        next_index = next_index + 1
    end
    return next_index
end

---@return string
function M.bin()
    local cli = Config.options.cli or {}
    return cli.bin or "pi"
end

--- Probe the pi binary for its raw `--version` output. Returns nil when the
--- probe fails (binary missing, non-zero exit, empty output). Overridable in
--- tests via `M._probe_version`.
---@return string?
function M._probe_version()
    local ok, out = pcall(vim.fn.system, { M.bin(), "--version" })
    if not ok or type(out) ~= "string" or out == "" or vim.v.shell_error ~= 0 then
        return nil
    end
    return out
end

--- Lazily resolve the pi binary version (`x.y.z`), caching the first probe.
--- Returns nil when the version could not be determined.
---@return string?
function M.pi_version()
    if version_probed then
        return cached_version
    end
    version_probed = true
    local out = M._probe_version()
    if out then
        cached_version = Compat.extract_version(out)
    end
    return cached_version
end

--- Split an arg into its flag name (dropping a `=value` suffix).
---@param arg string
---@return string
local function flag_name(arg)
    local eq = arg:find("=", 1, true)
    return eq and arg:sub(1, eq - 1) or arg
end

---@param args string[]
local function check_provider_pairing(args)
    local has_provider = false
    local has_model = false
    for _, arg in ipairs(args) do
        if type(arg) == "string" then
            local name = flag_name(arg)
            if name == "--provider" then
                has_provider = true
            elseif name == "--model" then
                has_model = true
            end
        end
    end
    if has_provider and not has_model and not warned_provider then
        warned_provider = true
        Notify.warn("cli.args sets --provider without --model; pi >= 1.0.0 requires both")
    end
end

--- Drop warn-once state and the cached version probe. Test hook.
function M._reset()
    warned = {}
    warned_gated = {}
    warned_version_unknown = false
    warned_provider = false
    warned_tools_override = false
    cached_version = nil
    version_probed = false
end

---@param args any
---@return string[]
function M.filter_args(args)
    if type(args) ~= "table" then
        return {}
    end

    local result = {} ---@type string[]
    local i = 1
    while i <= #args do
        local arg = args[i]
        if type(arg) ~= "string" or arg == "" then
            i = i + 1
        elseif arg == "--mode" then
            warn_filtered(arg)
            i = i + 2
        elseif arg:match("^%-%-mode=") or arg:match("^%-%-list%-models=") or arg:match("^%-%-export=") then
            warn_filtered(arg)
            i = i + 1
        elseif filtered_flags[arg] then
            warn_filtered(arg)
            i = skip_optional_values(args, i + 1, filtered_flags[arg])
        else
            local name = flag_name(arg)
            local min_version = GATED_ARGS[name]
            if not min_version then
                result[#result + 1] = arg
            else
                local version = M.pi_version()
                local cmp = version and Compat.compare_versions(version, min_version) or nil
                if version == nil then
                    if not warned_version_unknown then
                        warned_version_unknown = true
                        Notify.warn(
                            "Could not determine the pi version; passing "
                                .. name
                                .. " through unverified (requires pi "
                                .. min_version
                                .. "+)"
                        )
                    end
                    result[#result + 1] = arg
                elseif cmp == nil or cmp < 0 then
                    if not warned_gated[name] then
                        warned_gated[name] = true
                        Notify.warn(
                            "Ignoring " .. name .. ": requires pi " .. min_version .. " (found " .. version .. ")"
                        )
                    end
                else
                    result[#result + 1] = arg
                end
            end
            i = i + 1
        end
    end

    check_provider_pairing(result)

    return result
end

---@return string[]
function M.args()
    local cli = Config.options.cli or {}
    return M.filter_args(cli.args)
end

--- Drop every `--tools` / `-t` selection (separate value or `=value` form)
--- from a command array, in place.
---
--- Only the caller's local copy is touched: `M.args()` is the shared, filtered
--- view of `cli.args` and must keep the user's flags for parent processes.
---@param cmd string[]
---@return boolean stripped True when at least one selection was removed.
local function strip_tool_args(cmd)
    local kept = {} ---@type string[]
    local stripped = false
    local i = 1
    while i <= #cmd do
        local arg = cmd[i]
        if type(arg) ~= "string" then
            kept[#kept + 1] = arg
            i = i + 1
        else
            local name = flag_name(arg)
            if name == "--tools" or name == "-t" then
                stripped = true
                i = i + ((arg == name) and 2 or 1)
            else
                kept[#kept + 1] = arg
                i = i + 1
            end
        end
    end
    if stripped then
        for j = 1, #kept do
            cmd[j] = kept[j]
        end
        for j = #kept + 1, #cmd do
            cmd[j] = nil
        end
    end
    return stripped
end

--- Absolute path to the plugin root (the directory containing lua/).
---@return string
local function plugin_root()
    local source = debug.getinfo(1, "S").source
    if source:sub(1, 1) == "@" then
        source = source:sub(2)
    end
    return vim.fn.fnamemodify(source, ":h:h:h")
end

--- Absolute path to the bundled pi extension backing :PiTree.
---@return string
function M.tree_extension_path()
    return plugin_root() .. "/extensions/tree.ts"
end

--- Absolute path to the bundled pi extension backing the vision fallback.
---@return string
function M.vision_extension_path()
    return plugin_root() .. "/extensions/vision.ts"
end

--- Absolute path to the bundled pi extension backing auto session titles.
---@return string
function M.title_extension_path()
    return plugin_root() .. "/extensions/title.ts"
end

--- Absolute path to the bundled pi extension backing the todo tool
--- (todo_write + context reminders).
---@return string
function M.todo_extension_path()
    return plugin_root() .. "/extensions/todo.ts"
end

--- Absolute path to the bundled pi extension backing the ask tool (bounded
--- multiple-choice questions the model blocks on).
---@return string
function M.ask_extension_path()
    return plugin_root() .. "/extensions/ask.ts"
end

--- Absolute path to the bundled pi extension backing the session goal
--- (`/goal`, evaluator, auto-continue).
---@return string
function M.goal_extension_path()
    return plugin_root() .. "/extensions/goal.ts"
end

--- Absolute path to the bundled pi extension reporting the backend model
--- scope (pi --models / enabledModels) for :PiSelectModel fallback.
---@return string
function M.scoped_models_extension_path()
    return plugin_root() .. "/extensions/scoped-models.ts"
end

--- Absolute path to the bundled background bash tasks extension
--- (bash tool `run_in_background` override + `&`-prefix user bash).
---@return string
function M.bg_tasks_extension_path()
    return plugin_root() .. "/extensions/bg-tasks.ts"
end

--- Absolute path to the bundled sub-agent extension (parent sessions only).
---@return string
function M.subagent_extension_path()
    return plugin_root() .. "/extensions/subagent.ts"
end

--- Absolute path to the bundled sub-agent worker extension (child sessions only).
---@return string
function M.subagent_child_extension_path()
    return plugin_root() .. "/extensions/subagent-child.ts"
end

--- Absolute path to the bundled compaction extension: bounded file lists in
--- pi's default summarizer (L1), optional structured summaries (L2), the
--- post-compaction state snapshot (L3) and optional tool-result pruning (L4).
---@return string
function M.compaction_extension_path()
    return plugin_root() .. "/extensions/compaction.ts"
end

--- Absolute path to the bundled search-tools extension.
---@return string
function M.search_tools_extension_path()
    return plugin_root() .. "/extensions/search-tools.ts"
end

--- Absolute path to the bundled parallel-tools guidance extension.
---@return string
function M.parallel_tools_extension_path()
    return plugin_root() .. "/extensions/parallel-tools.ts"
end

--- Absolute path to the bundled progress-update extension (L1 system
--- guideline + L2 transient tail reminder, parent sessions only).
---@return string
function M.progress_updates_extension_path()
    return plugin_root() .. "/extensions/progress-updates.ts"
end

--- The two tools that make every `codemode` / `deferred` exposure tool reachable
--- (see pi's docs/mcp.md, "Control tool exposure").
---@type string[]
local MCP_REACH_TOOLS = { "codemode", "tool_search" }

--- Match a `--tools` entry against a tool name, mirroring pi's own matcher: an
--- entry without `*` compares exactly, `*` matches any run of characters.
---@param entry string
---@param name string
---@return boolean
local function tool_entry_matches(entry, name)
    if not entry:find("*", 1, true) then
        return entry == name
    end
    local pattern = entry:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%1"):gsub("%*", ".*")
    return name:find("^" .. pattern .. "$") ~= nil
end

--- Whether a child's `--tools` allowlist can still reach a single MCP tool.
---
--- pi keeps MCP tools registered whatever the list says (it only filters them
--- when an entry starts with `mcp__`), but their default `codemode` exposure
--- leaves them callable *only* from a `codemode` script or after `tool_search`
--- loads them — and `--tools` drops both of those from the registry like any
--- other tool name. So a list naming neither cannot reach one MCP tool; a list
--- with `+name`/`-name` entries is not an allowlist at all (pi keeps its default
--- selection), and an `mcp__` entry asks for MCP tools explicitly: both reach.
---@param tools string[]
---@return boolean
local function allowlist_reaches_mcp(tools)
    for _, entry in ipairs(tools) do
        if type(entry) == "string" then
            local head = entry:sub(1, 1)
            if head == "+" or head == "-" or entry:find("mcp__", 1, true) then
                return true
            end
            for _, reach in ipairs(MCP_REACH_TOOLS) do
                if tool_entry_matches(entry, reach) then
                    return true
                end
            end
        end
    end
    return false
end

--- `--no-mcp` is gated to pi >= 1.0.4 (see GATED_ARGS). An older or
--- unprobeable binary keeps MCP — and pi's one-line warning — rather than
--- failing to start on an unknown option.
---@return boolean
local function can_disable_mcp()
    local version = M.pi_version()
    if version == nil then
        return false
    end
    local cmp = Compat.compare_versions(version, GATED_ARGS["--no-mcp"])
    return cmp ~= nil and cmp >= 0
end

---@class pi.CliCommandOpts
---@field subagent? boolean false marks a child (sub-session) process: inject subagent-child.ts instead of subagent.ts (default: parent — inject subagent.ts).
---@field extra_args? string[] Extra args appended right after the configured `cli.args`, e.g. `{ "--fork", path }`. Used to bootstrap a session into a new process; plain pass-through (not filtered or version-gated).
---@field tools? string[] Child tool allowlist; when set it replaces `cli.args`' own --tools for this process.

---@param opts? pi.CliCommandOpts
---@return string[]
function M.command(opts)
    opts = opts or {}
    local cmd = { M.bin() }
    vim.list_extend(cmd, M.args())
    -- Session-bootstrap args ride directly behind the configured ones and
    -- never land after `--mode rpc`. Empty/non-string entries are dropped
    -- rather than poisoning the argv (a nil would make jobstart throw).
    if type(opts.extra_args) == "table" then
        for _, arg in ipairs(opts.extra_args) do
            if type(arg) == "string" and arg ~= "" then
                cmd[#cmd + 1] = arg
            end
        end
    end
    -- Inject the bundled extension that bridges session-tree navigation
    -- (:PiTree) into RPC mode; explicit -e paths work even if the user
    -- passed --no-extensions in cli.args.
    local tree = Config.options.tree or {}
    if tree.enabled ~= false then
        local ext = M.tree_extension_path()
        if vim.fn.filereadable(ext) == 1 then
            cmd[#cmd + 1] = "--extension"
            cmd[#cmd + 1] = ext
        end
    end
    -- Extension ORDER matters on pi v1.10: once any `before_agent_start`
    -- handler returns `{ systemPrompt }` (a whole-prompt replacement —
    -- vision, todo, subagent/child), pi drops later handlers' structured
    -- `systemPromptOptions` modifications, so their prompt guidelines never
    -- reach the model. Every extension that mutates the prompt structurally
    -- (search-tools, parallel-tools, progress-updates) must therefore be
    -- injected BEFORE the force-systemPrompt extensions below.
    --
    -- Inject the background bash tasks extension unconditionally (like
    -- title.ts): the foreground bash path delegates byte-for-byte to the
    -- built-in definition, so the override is inert until the model passes
    -- run_in_background or the user prefixes an interactive `!` command with
    -- `&`. Below pi 0.85.1 the extension may fail to load (exports used are
    -- verified on 0.85.1) — pi logs the load error and the session continues
    -- with stock bash; see :checkhealth pi. Kept ahead of search-tools: the
    -- search-tools e2e pins the production argv order (bg-tasks then
    -- search-tools).
    local bg_ext = M.bg_tasks_extension_path()
    if vim.fn.filereadable(bg_ext) == 1 then
        cmd[#cmd + 1] = "--extension"
        cmd[#cmd + 1] = bg_ext
    end
    -- Inject the bundled search-tools extension: search discipline in the
    -- system prompt, and a bash description that stops advertising grep/find.
    -- Structured prompt change: ahead of the force-systemPrompt extensions.
    local search_tools = Config.options.search_tools or {}
    if search_tools.enabled ~= false then
        local st_ext = M.search_tools_extension_path()
        if vim.fn.filereadable(st_ext) == 1 then
            cmd[#cmd + 1] = "--extension"
            cmd[#cmd + 1] = st_ext
        end
    end
    -- Inject the parallel-tool guidance extension unconditionally into every
    -- RPC process (parent and sub-session child). It adds one byte-constant
    -- promptGuidelines bullet so the model batches independent read-only calls
    -- in one assistant message while keeping dependent/mutating calls serial.
    -- Structural prompt change: ahead of the force-systemPrompt extensions.
    local parallel_ext = M.parallel_tools_extension_path()
    if vim.fn.filereadable(parallel_ext) == 1 then
        cmd[#cmd + 1] = "--extension"
        cmd[#cmd + 1] = parallel_ext
    end
    -- Inject the progress-update extension into parent sessions only: a
    -- sub-session reports back to its parent, not to the user, so
    -- `opts.subagent ~= false` gates it (same parent-only rule as ask.ts).
    -- Like ask.ts, there is deliberately no Config switch: the extension has
    -- fixed constants and no runtime file/env config. Structural prompt
    -- change (L1 `promptGuidelines`): ahead of the force-systemPrompt
    -- extensions.
    if opts.subagent ~= false then
        local progress_ext = M.progress_updates_extension_path()
        if vim.fn.filereadable(progress_ext) == 1 then
            cmd[#cmd + 1] = "--extension"
            cmd[#cmd + 1] = progress_ext
        end
    end
    -- Inject the vision fallback extension unconditionally (like tree.ts):
    -- it is a no-op unless a vision model is configured. The model reference
    -- travels via a runtime file the extension re-reads on every input event
    -- (PI_NVIM_VISION_FILE, see rpc.lua), so live setup() calls apply without
    -- respawning the RPC process. Force-systemPrompt extension: after the
    -- structured-modification extensions above.
    local ext = M.vision_extension_path()
    if vim.fn.filereadable(ext) == 1 then
        cmd[#cmd + 1] = "--extension"
        cmd[#cmd + 1] = ext
    end
    -- Inject the auto-title extension unconditionally (like vision.ts): it
    -- is a no-op unless enabled, and its options travel via a runtime file
    -- re-read on every turn_end (PI_NVIM_TITLE_FILE, see rpc.lua), so live
    -- setup() calls apply without respawning the RPC process.
    local title_ext = M.title_extension_path()
    if vim.fn.filereadable(title_ext) == 1 then
        cmd[#cmd + 1] = "--extension"
        cmd[#cmd + 1] = title_ext
    end
    -- Inject the model-scope bridge unconditionally (like title.ts): a no-op
    -- outside pi.nvim or on pi < 0.83.0. It reports the backend's resolved
    -- model scope (--models / enabledModels) via PI_NVIM_SCOPE_FILE so the
    -- :PiSelectModel picker can fall back from config.models to that scope.
    local scope_ext = M.scoped_models_extension_path()
    if vim.fn.filereadable(scope_ext) == 1 then
        cmd[#cmd + 1] = "--extension"
        cmd[#cmd + 1] = scope_ext
    end
    -- Inject the todo extension unconditionally (like title.ts) except when
    -- todo.enabled = false: the tool call itself is the only trigger, and its
    -- options travel via a runtime file re-read on every context event
    -- (PI_NVIM_TODO_FILE, see rpc.lua), so live setup() calls apply without
    -- respawning the RPC process. Injected for BOTH parent and child
    -- processes (no branching on opts.subagent): sub-sessions benefit from
    -- todo tracking too, and unlike the subagent tool there is no nesting
    -- risk (DESIGN-todo.md D4). Force-systemPrompt extension: after the
    -- structured-modification extensions above.
    local todo = Config.options.todo or {}
    if todo.enabled ~= false then
        local todo_ext = M.todo_extension_path()
        if vim.fn.filereadable(todo_ext) == 1 then
            cmd[#cmd + 1] = "--extension"
            cmd[#cmd + 1] = todo_ext
        end
    end
    -- Inject the goal extension into parent processes only (like ask: a child
    -- session cannot own the user's goal). Its options travel via a runtime
    -- file re-read by the extension, so live setup() calls apply without
    -- respawning the RPC process.
    if opts.subagent ~= false then
        local goal = Config.options.goal or {}
        if goal.enabled ~= false then
            local goal_ext = M.goal_extension_path()
            if vim.fn.filereadable(goal_ext) == 1 then
                cmd[#cmd + 1] = "--extension"
                cmd[#cmd + 1] = goal_ext
            end
        end
    end
    -- Inject the ask extension into parent processes only: a sub-session can
    -- never ask the user (the mechanism is disabled at that layer by design,
    -- see doc/ask.md), so `opts.subagent ~= false` gates it.
    --
    -- `ask.enabled` is deliberately NOT checked here. The extension reads it
    -- from PI_NVIM_ASK_FILE and registers inactive (`defaultActive: false`)
    -- when it is off, then reconciles the active tool set on every
    -- before_agent_start. Gating the injection instead would make only
    -- enabled -> disabled live: a process started with the tool off would never
    -- load the extension, so turning it back on would need a new session.
    if opts.subagent ~= false then
        local ask_ext = M.ask_extension_path()
        if vim.fn.filereadable(ask_ext) == 1 then
            cmd[#cmd + 1] = "--extension"
            cmd[#cmd + 1] = ask_ext
        end
    end
    -- Inject the sub-agent extension tree: parents get subagent.ts (orchestration
    -- tools + system-prompt note), children get subagent-child.ts (worker
    -- system-prompt note only — no tools, no nesting). subagent.enabled = false
    -- injects neither. Force-systemPrompt extension: after the
    -- structured-modification extensions above.
    local subagent = Config.options.subagent or {}
    if subagent.enabled ~= false then
        local sub_ext = opts.subagent ~= false and M.subagent_extension_path() or M.subagent_child_extension_path()
        if vim.fn.filereadable(sub_ext) == 1 then
            cmd[#cmd + 1] = "--extension"
            cmd[#cmd + 1] = sub_ext
        end
    end
    -- Inject the compaction extension unless it is disabled. Injected for BOTH
    -- parent and child processes: a sub-session compacts its own context, and
    -- the extension is inert until a compaction event fires. Its options travel
    -- via a runtime file re-read on every compaction event
    -- (PI_NVIM_COMPACTION_FILE, see rpc.lua), so live setup() calls apply
    -- without respawning the RPC process.
    local compaction = Config.options.compaction or {}
    if (compaction.extension or {}).enabled ~= false then
        local compaction_ext = M.compaction_extension_path()
        if vim.fn.filereadable(compaction_ext) == 1 then
            cmd[#cmd + 1] = "--extension"
            cmd[#cmd + 1] = compaction_ext
        end
    end

    -- A child tool allowlist replaces the whole tool selection on the pi side,
    -- so the user's own `--tools` in cli.args would fight it (the last flag
    -- would win silently). Strip it from this copy of the command and pass
    -- ours last.
    if type(opts.tools) == "table" and #opts.tools > 0 then
        if strip_tool_args(cmd) and not warned_tools_override then
            warned_tools_override = true
            Notify.warn("subagent.tools overrides --tools from cli.args for child processes")
        end
        cmd[#cmd + 1] = "--tools"
        cmd[#cmd + 1] = table.concat(opts.tools, ",")
        -- A child restricted away from `codemode` and `tool_search` cannot call
        -- one MCP tool, so ask pi to skip MCP for it: the servers would
        -- otherwise be connected (an HTTP round trip each) purely to leave
        -- every tool unreachable, and pi reports that in the editor once per
        -- spawn as "MCP tools are only reachable from the codemode or
        -- tool_search tool, but neither is active; they cannot be called."
        if not vim.tbl_contains(cmd, "--no-mcp") and not allowlist_reaches_mcp(opts.tools) and can_disable_mcp() then
            cmd[#cmd + 1] = "--no-mcp"
        end
    end
    cmd[#cmd + 1] = "--mode"
    cmd[#cmd + 1] = "rpc"
    return cmd
end

return M
