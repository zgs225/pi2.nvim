--- Shortest unique trailing path segments for @-mention completion.
---
--- Pure string logic: no Neovim API, no config read, no filesystem access. That
--- keeps it unit-testable headlessly and cheap enough for a per-keystroke path
--- (the prompt overlay shrinks the mentions of one buffer on every decorator
--- pass, and a completion popup runs it over the candidate list).
---
--- Candidates are workspace-relative, "/"-separated paths and a directory entry
--- ends with "/". That trailing slash belongs to the *basename*, so the file
--- `lua/pi` and the directory `lua/pi/` are two different basenames: they are
--- never disambiguated against each other because they already differ.

local M = {}

--- A completion label and the prefix it consumed.
---@class pi.CompletionLabel
---@field label string shortest unique trailing path, e.g. "pi/init.lua"; a directory keeps its trailing "/"
---@field detail string? the parent prefix consumed by the label, e.g. "lua/"; nil when nothing was dropped

--- One parsed candidate path.
---@class pi.CompletionLabelParts
---@field segments string[] path segments, basename last and without its trailing slash
---@field dir boolean the candidate is a directory (its input ended with "/")

--- Split a candidate into segments, remembering whether it is a directory.
---@param path string
---@return pi.CompletionLabelParts
local function parse(path)
    local body = path
    local dir = false
    if body:sub(-1) == "/" then
        dir = true
        body = body:sub(1, -2)
    end
    local segments = {}
    local start = 1
    while true do
        local slash = body:find("/", start, true)
        if not slash then
            segments[#segments + 1] = body:sub(start)
            break
        end
        segments[#segments + 1] = body:sub(start, slash - 1)
        start = slash + 1
    end
    return { segments = segments, dir = dir }
end

--- Render the last `depth` segments as a label, keeping a directory's slash.
---@param parts pi.CompletionLabelParts
---@param depth integer trailing segment count; 1 is the basename
---@return string
local function render(parts, depth)
    local segments = parts.segments
    local count = #segments
    local label = table.concat(segments, "/", count - depth + 1, count)
    if parts.dir then
        return label .. "/"
    end
    return label
end

--- Shortest unique trailing path segments for a candidate set.
---
--- A basename that occurs once keeps itself (`detail` = the prefix it dropped).
--- A shared basename grows one parent segment at a time, level by level: at each
--- depth every candidate still colliding with a sibling grows, one that is
--- already unique stops. Growth is capped at the whole path, so two identical
--- inputs (a caller bug) settle on the same whole path instead of looping.
---@param paths string[] workspace-relative, "/"-separated; a directory entry ends with "/"
---@return table<string, pi.CompletionLabel> keyed by the exact input path string
function M.unique(paths)
    local count = #paths
    ---@type pi.CompletionLabelParts[]
    local parts = {}
    ---@type table<string, integer[]> rendered basename -> candidate indexes
    local groups = {}
    for index = 1, count do
        local parsed = parse(paths[index])
        parts[index] = parsed
        local basename = render(parsed, 1)
        local group = groups[basename]
        if group then
            group[#group + 1] = index
        else
            groups[basename] = { index }
        end
    end

    ---@type table<integer, integer> candidate index -> trailing segment count
    local depth = {}
    for index = 1, count do
        depth[index] = 1
    end

    for _, group in pairs(groups) do
        -- Only the members that still collide at the current depth are pending;
        -- a member that became unique keeps its depth, and a label with a
        -- different segment count can never equal it later.
        ---@type integer[]?
        local pending = group
        while pending do
            ---@type table<string, integer[]>
            local buckets = {}
            for _, index in ipairs(pending) do
                local label = render(parts[index], depth[index])
                local bucket = buckets[label]
                if bucket then
                    bucket[#bucket + 1] = index
                else
                    buckets[label] = { index }
                end
            end
            local grown = {}
            for _, bucket in pairs(buckets) do
                if #bucket > 1 then
                    for _, index in ipairs(bucket) do
                        if depth[index] < #parts[index].segments then
                            depth[index] = depth[index] + 1
                            grown[#grown + 1] = index
                        end
                    end
                end
            end
            if #grown == 0 then
                break
            end
            pending = grown
        end
    end

    ---@type table<string, pi.CompletionLabel>
    local labels = {}
    for index = 1, count do
        local path = paths[index]
        local label = render(parts[index], depth[index])
        local prefix = path:sub(1, #path - #label)
        labels[path] = {
            label = label,
            detail = prefix ~= "" and prefix or nil,
        }
    end
    return labels
end

return M
