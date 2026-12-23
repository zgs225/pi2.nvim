---@class pi.Compat
---@field min_supported string minimum pi version supported by this plugin
---@field validated string latest pi version manually validated against this plugin
---@field vision_min_supported string minimum pi version for the bundled vision fallback extension (extensions/vision.ts)
---@field title_min_supported string minimum pi version for the bundled auto-title extension (extensions/title.ts)
---@field scoped_models_min_supported string minimum pi version for the bundled model-scope bridge extension (extensions/scoped-models.ts)
---@field bg_tasks_min_supported string minimum pi version for the bundled background bash tasks extension (extensions/bg-tasks.ts)
---@field compaction_min_supported string minimum pi version for the bundled compaction extension (extensions/compaction.ts)
---@field progress_updates_min_supported string minimum pi version for the bundled progress-update extension (extensions/progress-updates.ts)
---@field goal_min_supported string minimum pi version for the bundled goal extension (extensions/goal.ts)
local M = {
    -- Keep these in sync with release validation notes.
    min_supported = "0.65.2",
    validated = "1.1.0",
    -- The vision extension needs ctx.sessionManager.buildContextEntries()
    -- (pi 0.80.4+) and a public ModelRegistry.getProvider() (pi 0.81.0+);
    -- 0.81-0.83.x goes through provider.streamSimple(), 0.84.0+ through
    -- ModelRegistry.complete(). Validated on 0.83.0 (see git log for
    -- extensions/vision.ts).
    vision_min_supported = "0.81.0",
    -- The title extension uses pi.setSessionName() / pi.getSessionName()
    -- (extensions since 0.44.0) and the extension turn_end event (hooks
    -- since 0.18.0, extension events before 0.44.0). Below the floor the
    -- extension fails to load and sessions stay unnamed (first-message
    -- fallback) — no crash.
    --
    -- The settle-time refinement (T2) additionally listens for agent_settled,
    -- which only exists since pi 0.80.4. Registering an event that does not
    -- exist does not throw, so on older pi T2 simply never fires and the
    -- extension degrades to the first-turn draft only — which is why the floor
    -- stays at 0.44.0 rather than rising for an optional improvement.
    title_min_supported = "0.44.0",
    -- The model-scope bridge reads ctx.scopedModels, exposed in pi 0.83.0+
    -- (upstream #7191/#7215). Below the floor the property is absent and the
    -- bridge stays silent: :PiSelectModel falls back to config.models or the
    -- full model list — degraded scope mirroring, no crash.
    scoped_models_min_supported = "0.83.0",
    -- The bg-tasks extension overrides the built-in bash tool via
    -- pi.registerTool() and reports completions via pi.sendMessage(), and
    -- delegates the foreground path to createBashToolDefinition()/getShellConfig()
    -- re-exported from the package root. Those root re-exports are verified on
    -- pi 0.85.1; the exact introduction version is unknown (NOTE(verify)), so
    -- the floor is set to the validated version. Below the floor the extension
    -- fails to load and pi logs the error — sessions keep stock bash, no crash,
    -- and :PiTasks simply stays empty.
    bg_tasks_min_supported = "0.85.1",
    -- The compaction extension uses session_before_compact / session_compact /
    -- session_compact_failed with the `preparation.fileOps` Sets, the
    -- `session_compact` event's `compactionEntry.details`, `pi.appendEntry()`
    -- and the `context` hook. Those shapes are verified on pi 1.6.0; below the
    -- floor the extension fails to load and pi logs the error — compaction
    -- keeps pi's stock behaviour, no crash.
    compaction_min_supported = "1.6.0",
    -- The progress-update extension's L2 transient reminders register
    -- `context_with_system`, added in pi 0.87.0. Below the floor that event
    -- never fires (no crash) and long runs stay one collapsed group until the
    -- final answer; L1 still applies when `systemPromptOptions` exists.
    progress_updates_min_supported = "0.87.0",
    -- The goal extension uses agent_settled, modelRegistry.complete,
    -- appendUsage and the context hook; verified on pi 1.10.0. Below the floor
    -- the extension fails to load and /goal is unavailable — no crash.
    goal_min_supported = "1.10.0",
}

---@param version string
---@return integer[]?
local function parse_version(version)
    local major, minor, patch = version:match("^(%d+)%.(%d+)%.(%d+)$")
    if not major then
        return nil
    end
    return { tonumber(major), tonumber(minor), tonumber(patch) }
end

---Extract `x.y.z` from arbitrary version output (e.g. `pi v0.65.2`).
---@param text string
---@return string?
function M.extract_version(text)
    return text:match("(%d+%.%d+%.%d+)")
end

---Compare two semantic versions (`x.y.z`).
---@param a string
---@param b string
---@return integer? cmp returns -1, 0, 1; nil when parsing fails
function M.compare_versions(a, b)
    local av = parse_version(a)
    local bv = parse_version(b)
    if not av or not bv then
        return nil
    end

    for i = 1, 3 do
        if av[i] < bv[i] then
            return -1
        elseif av[i] > bv[i] then
            return 1
        end
    end

    return 0
end

return M
