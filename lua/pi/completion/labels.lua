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
---
--- Each candidate carries its current label string, so a growth round prepends
--- the newly consumed segment instead of re-rendering the path from scratch:
--- one O(#pending) round, never O(#pending * depth).

local M = {}

--- A completion label and the prefix it consumed.
---@class pi.CompletionLabel
---@field label string shortest unique trailing path, e.g. "pi/init.lua"; a directory keeps its trailing "/"
---@field detail string? the parent prefix consumed by the label, e.g. "lua/"; nil when nothing was dropped

--- Split a candidate into segments, remembering whether it is a directory.
--- Returning two values (instead of a parts table) keeps the per-candidate
--- allocation count down on a list of thousands.
---@param path string
---@return string[] segments path segments, basename last and without its trailing slash
---@return boolean dir the candidate is a directory (its input ended with "/")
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
    return segments, dir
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
    ---@type table<integer, string[]> candidate index -> segments, basename last
    local segments_of = {}
    ---@type table<integer, integer> candidate index -> segments the label does not show yet
    local remaining = {}
    ---@type table<integer, string> candidate index -> label at the current depth
    local label = {}
    ---@type table<string, integer[]> rendered basename -> candidate indexes
    local groups = {}
    for index = 1, count do
        local segments, dir = parse(paths[index])
        local total = #segments
        segments_of[index] = segments
        remaining[index] = total - 1
        -- The depth-1 label is the bare basename, slash included for a directory.
        local basename = segments[total]
        if dir then
            basename = basename .. "/"
        end
        label[index] = basename
        local group = groups[basename]
        if group then
            group[#group + 1] = index
        else
            groups[basename] = { index }
        end
    end

    for _, group in pairs(groups) do
        -- A lone candidate cannot collide with anything, so it keeps its depth
        -- without a single table lookup.
        if #group > 1 then
            -- `group` is already the first round's only bucket: every member
            -- shares the basename label, so round 1 needs no bucketing pass.
            -- Later rounds re-bucket only what still collides; a member that
            -- became unique keeps its depth, and a member that ran out of
            -- segments cannot equal a sibling that kept growing.
            ---@type integer[][] buckets, each holding the indexes sharing one label
            local buckets = { group }
            while true do
                local grown = {}
                for b = 1, #buckets do
                    local bucket = buckets[b]
                    for i = 1, #bucket do
                        local index = bucket[i]
                        local left = remaining[index]
                        if left > 0 then
                            remaining[index] = left - 1
                            -- `left` is exactly the segment in front of the
                            -- current label, so prepending it IS the next
                            -- render: a trailing "/" of a directory label is a
                            -- suffix and survives untouched.
                            label[index] = segments_of[index][left] .. "/" .. label[index]
                            grown[#grown + 1] = index
                        end
                    end
                end
                if #grown == 0 then
                    break
                end
                -- Re-hash the labels that just changed. A bucket that ends up
                -- with one member is dropped: it has nothing left to collide
                -- with.
                local by_label = {}
                local next_buckets = {}
                for i = 1, #grown do
                    local index = grown[i]
                    local current = label[index]
                    local bucket = by_label[current]
                    if bucket then
                        local size = #bucket + 1
                        bucket[size] = index
                        if size == 2 then
                            next_buckets[#next_buckets + 1] = bucket
                        end
                    else
                        by_label[current] = { index }
                    end
                end
                buckets = next_buckets
            end
        end
    end

    ---@type table<string, pi.CompletionLabel>
    local labels = {}
    for index = 1, count do
        local path = paths[index]
        local label_text = label[index]
        local prefix = path:sub(1, #path - #label_text)
        labels[path] = {
            label = label_text,
            detail = prefix ~= "" and prefix or nil,
        }
    end
    return labels
end

return M
