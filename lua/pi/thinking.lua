--- Thinking controls: visibility toggle and level selection.

local M = {}

local Notify = require("pi.notify")

---@type string[]
local LEVELS = { "off", "minimal", "low", "medium", "high", "xhigh" }

--- Toggle thinking block visibility.
---@param session pi.Session
function M.toggle(session)
    session.chat:toggle_thinking()
end

--- Send set_thinking_level RPC and refresh state on success.
---@param session pi.Session
---@param level string
---@param pin? boolean Keep `pinned_config.thinking_level` in sync, so a later `:PiNewSession` starts on the same level
local function set_level(session, level, pin)
    local Sessions = require("pi.sessions.manager")
    session.rpc:send({ type = "set_thinking_level", level = level }, function(res)
        vim.schedule(function()
            if res.success then
                if pin then
                    Sessions.update_pinned_config(session, { thinking_level = level })
                end
                Sessions.refresh_state(session)
            else
                Notify.warn("Current model does not support thinking")
            end
        end)
    end)
end

--- Send set_thinking_level RPC, pin the level, and refresh state on success.
---@param session pi.Session
---@param level string
function M.set(session, level)
    set_level(session, level, true)
end

--- Cycle to the next thinking level, pinning it and refreshing state on success.
---@param session pi.Session
function M.cycle(session)
    local Sessions = require("pi.sessions.manager")
    session.rpc:send({ type = "cycle_thinking_level" }, function(res)
        vim.schedule(function()
            if res.success and type(res.data) == "table" then
                if type(res.data.level) == "string" then
                    Sessions.update_pinned_config(session, { thinking_level = res.data.level })
                end
                Sessions.refresh_state(session)
            else
                Notify.warn("Current model does not support thinking")
            end
        end)
    end)
end

--- Fetch available thinking levels from the backend, then call fn with them.
--- Falls back to the built-in level list when the fetch fails, so the
--- picker stays usable even if the backend call errors.
---@param session pi.Session
---@param fn fun(levels: string[])
function M.with_available(session, fn)
    session.rpc:send({ type = "get_available_thinking_levels" }, function(res)
        vim.schedule(function()
            local levels
            if res.success then
                levels = (res.data or {}).levels or {}
            else
                Notify.warn((res.error or "Failed to fetch thinking levels") .. "; using defaults")
                levels = LEVELS
            end
            if #levels == 0 then
                Notify.warn("Current model does not support thinking")
                return
            end
            fn(levels)
        end)
    end)
end

--- Apply `models.thinking` to a session that is starting fresh.
--- The level is validated against what the current model actually offers
--- first: an unknown level warns once with the real choices and leaves the
--- engine's default in place instead of sending a request the engine would
--- reject. Silent on success; the level is pinned so `:PiNewSession` keeps it.
---@param session pi.Session
---@param level string configured `models.thinking`
function M.apply_config(session, level)
    M.with_available(session, function(levels)
        if not vim.tbl_contains(levels, level) then
            Notify.warn(string.format("Unknown thinking level %q (available: %s)", level, table.concat(levels, ", ")))
            return
        end
        set_level(session, level, true)
    end)
end

--- Select a thinking level from a picker (rendered through vim.ui.select).
--- The picker lists only the levels the current model actually supports;
--- the built-in list is used as a fallback if the fetch fails.
---@param session pi.Session
function M.select(session)
    local Dialog = require("pi.ui.dialog")
    M.with_available(session, function(levels)
        Dialog.select({ title = "Thinking level", options = levels, kind = "pi-thinking-level" }, function(choice)
            if not choice then
                return
            end
            M.set(session, choice)
        end)
    end)
end

return M
