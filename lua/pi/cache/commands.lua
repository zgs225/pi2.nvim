--- Slash-command cache — fetches available /commands from the pi RPC process.

---@class pi.SourceInfo
---@field path string absolute file path to the command source
---@field source string source identifier
---@field scope? "user"|"project"|"temporary"
---@field origin? string
---@field baseDir? string

---@class pi.SlashCommand
---@field name string command name (invoke with /name)
---@field description? string human-readable description
---@field source "extension"|"prompt"|"skill"|"local"
---@field sourceInfo? pi.SourceInfo structured source metadata from pi RPC

local M = {}

---@type pi.SlashCommand[]
local cache = {}

--- Built-in slash commands handled locally by `Chat:_send_message`, not provided
--- by the pi backend (`/tree` is also a backend extension command when
--- `tree.enabled` is on — the backend entry wins the dedupe and this stays the
--- fallback for when the extension is disabled or the cache is still empty).
---@type pi.SlashCommand[]
local local_commands = {
    { name = "new", description = "Start a fresh conversation", source = "local" },
    { name = "tree", description = "Open the session tree navigator", source = "local" },
    { name = "fork", description = "Fork a new session from a past user message", source = "local" },
    { name = "clone", description = "Clone the current branch into a new session", source = "local" },
    { name = "loop", description = "Repeat a prompt on an interval, cron or self-paced schedule", source = "local" },
}

---@type boolean
local fetched = false

---@type number
local last_fetch_time = 0

local REFETCH_INTERVAL_NS = 30e9 -- 30 seconds

--- Replace the cached command list.
---@param commands pi.SlashCommand[]
function M.set(commands)
    cache = commands
    fetched = true
end

--- Get the cached command list (may be empty if not yet fetched).
---@return pi.SlashCommand[]
function M.list()
    return cache
end

--- Get the built-in local command list.
---@return pi.SlashCommand[]
function M.local_list()
    return local_commands
end

--- Whether commands have been fetched at least once.
---@return boolean
function M.is_ready()
    return fetched
end

--- Clear the cache so the next access triggers a fresh fetch.
function M.invalidate()
    cache = {}
    fetched = false
end

--- Fetch commands from an RPC session and update the cache.
---@param rpc pi.Rpc
---@param callback? fun(commands: pi.SlashCommand[])
function M.fetch(rpc, callback)
    last_fetch_time = vim.uv.hrtime()
    rpc:send({ type = "get_commands" }, function(msg)
        if msg.success and msg.data and msg.data.commands then
            M.set(msg.data.commands)
        end
        if callback then
            vim.schedule(function()
                callback(cache)
            end)
        end
    end)
end

--- Refetch commands if enough time has passed since the last fetch.
---@param rpc pi.Rpc
function M.refresh(rpc)
    local now = vim.uv.hrtime()
    if now - last_fetch_time >= REFETCH_INTERVAL_NS then
        M.fetch(rpc)
    end
end

--- Whether a command matches a lowercased prefix (case-insensitive).
--- Skills are also matched by their short name (after "skill:").
---@param cmd pi.SlashCommand
---@param lprefix string
---@return boolean
local function matches_prefix(cmd, lprefix)
    local lname = cmd.name:lower()
    if lname:sub(1, #lprefix) == lprefix then
        return true
    end
    if cmd.source == "skill" then
        local short = lname:match("^skill:(.+)$")
        if short and short:sub(1, #lprefix) == lprefix then
            return true
        end
    end
    return false
end

--- Find commands matching a prefix (case-insensitive), including local commands.
--- Skills are also matched by their short name (after "skill:").
--- Local commands are skipped when a cached backend command has the same name.
---@param prefix string typed text after /
---@return pi.SlashCommand[]
function M.match(prefix)
    ---@type pi.SlashCommand[]
    local matches = {}
    ---@type table<string, boolean>
    local seen = {}
    if prefix == "" then
        for _, cmd in ipairs(cache) do
            seen[cmd.name] = true
            matches[#matches + 1] = cmd
        end
        for _, cmd in ipairs(local_commands) do
            if not seen[cmd.name] then
                seen[cmd.name] = true
                matches[#matches + 1] = cmd
            end
        end
        return matches
    end
    local lprefix = prefix:lower()
    for _, cmd in ipairs(cache) do
        if matches_prefix(cmd, lprefix) then
            seen[cmd.name] = true
            matches[#matches + 1] = cmd
        end
    end
    for _, cmd in ipairs(local_commands) do
        if not seen[cmd.name] and matches_prefix(cmd, lprefix) then
            seen[cmd.name] = true
            matches[#matches + 1] = cmd
        end
    end
    return matches
end

return M
