--- Shared matching logic for @-mention and /command completion sources.

local CommandsCache = require("pi.cache.commands")
local Providers = require("pi.mention_providers")
local Labels = require("pi.completion.labels")
local Rank = require("pi.completion.rank")

local M = {}

--- Workspace cwd of the current tab's session (nil = Neovim's cwd).
---
--- The project file cache is workspace-scoped, and a worktree (or resumed)
--- session's cwd is not Neovim's. Resolved lazily and defensively: completion
--- must keep working when the session layer is unavailable (startup, a tab
--- without a session, specs).
---@return string?
local function session_cwd()
    local ok, manager = pcall(require, "pi.sessions.manager")
    if not ok or type(manager) ~= "table" or type(manager.get) ~= "function" then
        return nil
    end
    local ok_get, session = pcall(manager.get)
    if not ok_get or type(session) ~= "table" then
        return nil
    end
    local cwd = session.cwd
    return type(cwd) == "string" and cwd ~= "" and cwd or nil
end

--- How many fuzzy results the ranked window keeps. Completion menus page
--- through far fewer than this; on huge repos an unbounded fuzzy scan is
--- the dominant per-keystroke cost, so only the BEST this many are kept.
local MAX_FUZZY_RESULTS = 100

--- Subsequence check on already-lowercased strings.
---@param lquery string lowercased query
---@param ltarget string lowercased target
---@return boolean
local function fuzzy_match_lower(lquery, ltarget)
    local qi = 1
    local ql = #lquery
    for ti = 1, #ltarget do
        if ltarget:byte(ti) == lquery:byte(qi) then
            qi = qi + 1
            if qi > ql then
                return true
            end
        end
    end
    return false
end

--- Check if all characters of query appear in order in target (case-insensitive).
---@param query string
---@param target string
---@return boolean
function M.fuzzy_match(query, target)
    return fuzzy_match_lower(query:lower(), target:lower())
end

--- Per-item presentation context handed to a `complete_files` callback. The
--- callback renders it and may ignore it (a 3-argument callback keeps working).
---@class pi.CompletionItemCtx
---@field dir_first boolean the query ended with "/" — directory items must outrank files
---@field label string display label WITHOUT the glyph ("pi/init.lua"); fuzzy items get the full path
---@field detail string? parent prefix consumed by the label ("lua/"), nil when nothing was dropped
---@field score integer? rank score of a fuzzy item (higher is better), nil for prefix matches

--- Two-pass file matching: prefix matches (with directory collapsing), then the
--- best MAX_FUZZY_RESULTS ranked fuzzy matches — basenames first, whole paths as
--- a top-up, directories included alongside files.
--- Calls make_item(path_or_dir, kind, is_fuzzy, ctx) for each result.
--- kind is "file" or "dir". Results are returned in priority order.
---@param prefix string typed text after @
---@param make_item fun(path: string, kind: "file"|"dir", is_fuzzy: boolean, ctx: pi.CompletionItemCtx): table
---@return table[]
function M.complete_files(prefix, make_item)
    -- Lazy: the file cache belongs to the workspace, so it is only consulted
    -- once there is a query, with the session cwd (not Neovim's).
    local FilesCache = require("pi.cache.files")
    local project_files = FilesCache.list(session_cwd())
    local completion = require("pi.config").options.completion or {}
    -- A trailing "/" means the user is navigating INTO a directory, so the
    -- caller wants directories ranked above files (default on).
    local dir_first = prefix:sub(-1) == "/" and completion.dir_first ~= false
    local items = {}
    local seen_dirs = {}
    local seen_files = {}
    local prefix_matched = {}

    local plen = #prefix
    local first_byte = plen > 0 and prefix:byte(1) or nil

    -- Pass 1: prefix matches with directory collapsing. Collected first so the
    -- labels can be derived from exactly this candidate set and the emitted
    -- order can be decided (dir-first or collection order) before calling out.
    ---@type string[]
    local pass1_paths = {}
    ---@type boolean[]
    local pass1_dirs = {}
    for _, path in ipairs(project_files) do
        if plen == 0 or (path:byte(1) == first_byte and path:sub(1, plen) == prefix) then
            if plen > 0 then
                prefix_matched[path] = true
            end
            local slash = path:find("/", plen + 1)
            if slash then
                local dir = path:sub(1, slash)
                if not seen_dirs[dir] then
                    seen_dirs[dir] = true
                    pass1_paths[#pass1_paths + 1] = dir
                    pass1_dirs[#pass1_dirs + 1] = true
                end
            elseif not seen_files[path] then
                -- FilesCache normally returns unique paths and directories are
                -- already collapsed by `seen_dirs`; a corpus that repeats a path
                -- still emits it exactly once.
                seen_files[path] = true
                pass1_paths[#pass1_paths + 1] = path
                pass1_dirs[#pass1_dirs + 1] = false
            end
        end
    end

    -- One label pass over the pass-1 candidates (compact_paths off keeps the
    -- full path and no detail, so the map is not even built).
    ---@type table<string, pi.CompletionLabel>?
    local labels
    if completion.compact_paths ~= false then
        labels = Labels.unique(pass1_paths)
    end

    --- Emit one pass-1 candidate in the final order.
    ---@param index integer
    local function emit(index)
        local path = pass1_paths[index]
        local kind = pass1_dirs[index] and "dir" or "file"
        local label = path
        local detail = nil
        if labels then
            local info = labels[path]
            if info then
                label = info.label
                detail = info.detail
            end
        end
        items[#items + 1] = make_item(path, kind, false, {
            dir_first = dir_first,
            label = label,
            detail = detail,
        })
    end

    if dir_first then
        for i = 1, #pass1_paths do
            if pass1_dirs[i] then
                emit(i)
            end
        end
        for i = 1, #pass1_paths do
            if not pass1_dirs[i] then
                emit(i)
            end
        end
    else
        for i = 1, #pass1_paths do
            emit(i)
        end
    end

    -- Pass 2: ranked fuzzy matches. Tier A scores BASENAMES, so "@init" hits
    -- every init.lua first; Tier B tops the same window up with whole-path
    -- matches. Both feed one bounded top-k heap, so the result is the BEST
    -- MAX_FUZZY_RESULTS rather than the first ones, and everything reads the
    -- per-cache memo (no path is lowercased per keystroke).
    if plen > 0 then
        local memo = Rank.memo(project_files)
        local sensitive, needle = Rank.needle(prefix)
        local nlen = #needle
        local top = Rank.top(MAX_FUZZY_RESULTS)
        local pushed = {}
        local has_slash = needle:find("/", 1, true) ~= nil
        local file_set = memo.files
        local dir_set = memo.dirs

        --- Append the ranked window, best first.
        local function emit_ranked()
            for _, entry in ipairs(top:list()) do
                items[#items + 1] = make_item(entry.path, entry.path:sub(-1) == "/" and "dir" or "file", true, {
                    dir_first = dir_first,
                    label = entry.path,
                    detail = nil,
                    score = entry.score,
                })
            end
        end

        --- Offer one candidate to the window. `pushed` guarantees a path never
        --- shows up twice (Tier B would otherwise re-add every Tier A hit).
        ---@param path string
        ---@param score integer
        local function push(path, score)
            if pushed[path] then
                return
            end
            pushed[path] = true
            top:push(path, score)
        end

        -- Directories pass 1 already emitted, copied once (pairs() order is
        -- not stable, but the blocking test is).
        ---@type string[]
        local emitted_dirs = {}
        for dir in pairs(seen_dirs) do
            emitted_dirs[#emitted_dirs + 1] = dir
        end

        --- Whether pass 1 lists this very directory (or the level above it does).
        ---
        --- Pass 1 derives a candidate from each matching file's first segment
        --- boundary after the typed prefix, so "the trailing slash is the first
        --- slash at/after the prefix" is exactly its own criterion, including its
        --- case sensitivity (`path:sub(1, plen) == prefix`).
        ---@param dir string directory path with a trailing "/"
        ---@return boolean
        local function pass1_lists(dir)
            return #dir > plen and dir:sub(1, plen) == prefix and dir:find("/", plen + 1, true) == #dir
        end

        --- Whether a fuzzy directory candidate would only repeat navigation
        --- pass 1 already offers. A directory pass 1 does NOT list stays
        --- reachable, including one whose own basename is the typed text.
        ---@param dir string directory path with a trailing "/"
        ---@param lower string `dir:lower()` from the memo
        ---@param name string basename of `dir` in ORIGINAL case
        ---@return boolean
        local function dir_blocked(dir, lower, name)
            if has_slash then
                -- A query with a "/" is a navigation query: pass 1 owns it, and
                -- the ranked pass must not re-list the levels it already shows.
                return true
            end
            if pass1_lists(dir) then
                return true -- pass 1 already emits it, do not repeat it
            end
            if name == prefix then
                -- NAME_EXACT: the directory's OWN basename is exactly the typed
                -- text, which outranks the ancestor pass 1 collapsed it into
                -- ("xylophone/src/x/" for "x"). Case-EXACT on purpose — a case
                -- variant such as "LUA/" for "lua" falls to the rule below.
                return false
            end
            if lower:sub(1, nlen) == needle then
                -- The typed text already reaches this directory once case is
                -- ignored. Pass 1 lists that level when the case matches, and
                -- when it does not the same level is reachable there under the
                -- spelling the cache uses — so a second entry here would only
                -- duplicate that navigation ("LI/" for "li").
                return true
            end
            for i = 1, #emitted_dirs do
                local emitted = emitted_dirs[i]
                if dir:sub(1, #emitted) == emitted then
                    return true -- below a directory pass 1 emitted (deeper levels)
                end
            end
            return false
        end

        if not has_slash then
            -- Tier A: the basename is what the user is typing, so a hit there
            -- earns the name bonus.
            for i = 1, #file_set.paths do
                local path = file_set.paths[i]
                if not prefix_matched[path] then
                    local name = sensitive and file_set.names[i] or file_set.lnames[i]
                    local score = Rank.score(name, path, file_set.bstart[i], needle)
                    if score then
                        push(path, score + (name == needle and Rank.NAME_EXACT or Rank.NAME_BONUS))
                    end
                end
            end
            for i = 1, #dir_set.paths do
                local dir = dir_set.paths[i]
                local name = dir_set.names[i]
                if not dir_blocked(dir, dir_set.lower[i], name) then
                    -- `name` stays original-case for the blocking rule above; the
                    -- score reads the same case the needle does.
                    local scored = sensitive and name or dir_set.lnames[i]
                    local score = Rank.score(scored, dir, dir_set.bstart[i], needle)
                    if score then
                        push(dir, score + (scored == needle and Rank.NAME_EXACT or Rank.NAME_BONUS))
                    end
                end
            end
            -- No early return when the window filled up in Tier A: Tier B must
            -- still compete, or a much better whole-path match would be dropped
            -- purely because 100 basename hits existed. The heap keeps the best
            -- MAX_FUZZY_RESULTS of both tiers.
        end

        -- Tier B: whole-path scan tops the window up. A "/" query never ran
        -- Tier A, so it is always scanned here.
        for i = 1, #file_set.paths do
            local path = file_set.paths[i]
            if not pushed[path] and not prefix_matched[path] then
                local score = Rank.score(sensitive and path or file_set.lower[i], path, 0, needle)
                if score then
                    push(path, score)
                end
            end
        end
        for i = 1, #dir_set.paths do
            local dir = dir_set.paths[i]
            local lower = dir_set.lower[i]
            if not pushed[dir] and not dir_blocked(dir, lower, dir_set.names[i]) then
                local score = Rank.score(sensitive and dir or lower, dir, 0, needle)
                if score then
                    push(dir, score)
                end
            end
        end

        emit_ranked()
    end

    return items
end

--- Two-pass dynamic-provider matching: case-insensitive prefix matches
--- first, then fuzzy matches. Providers are few, so both passes are cheap.
--- Calls make_item(provider, is_fuzzy) for each result.
---@param prefix string typed text after @
---@param make_item fun(provider: pi.MentionProvider, is_fuzzy: boolean): table
---@return table[]
function M.complete_providers(prefix, make_item)
    local lprefix = prefix:lower()
    local items = {}
    local seen = {}

    -- Pass 1: prefix matches on name (case-insensitive)
    for _, provider in ipairs(Providers.list()) do
        local lname = provider.name:lower()
        if lname:sub(1, #lprefix) == lprefix then
            seen[provider.name] = true
            items[#items + 1] = make_item(provider, false)
        end
    end

    -- Pass 2: fuzzy matches on name
    if lprefix ~= "" then
        for _, provider in ipairs(Providers.list()) do
            if not seen[provider.name] and fuzzy_match_lower(lprefix, provider.name:lower()) then
                items[#items + 1] = make_item(provider, true)
            end
        end
    end

    return items
end

--- Two-pass command matching: prefix matches then fuzzy matches.
--- Skills are also matched by their short name (after "skill:").
--- Local commands are included alongside backend commands, with duplicate
--- names deduped in favor of the backend command.
--- Calls make_item(cmd, is_fuzzy) for each result.
---@param prefix string typed text after /
---@param make_item fun(cmd: pi.SlashCommand, is_fuzzy: boolean): table
---@return table[]
function M.complete_commands(prefix, make_item)
    local commands = CommandsCache.list()
    local local_commands = CommandsCache.local_list()
    if prefix == "" then
        local items = {}
        local seen = {}
        for _, cmd in ipairs(commands) do
            seen[cmd.name] = true
            items[#items + 1] = make_item(cmd, false)
        end
        for _, cmd in ipairs(local_commands) do
            if not seen[cmd.name] then
                seen[cmd.name] = true
                items[#items + 1] = make_item(cmd, false)
            end
        end
        return items
    end

    local lprefix = prefix:lower()
    local items = {}
    local seen = {}
    local backend_names = {}

    --- Check if lprefix is a prefix of name.
    ---@param name string already lowercased
    local function is_prefix(name)
        return name:sub(1, #lprefix) == lprefix
    end

    --- Get the short name for skills (after "skill:"), or nil.
    ---@param cmd pi.SlashCommand
    ---@return string? lowercased short name
    local function skill_short(cmd)
        if cmd.source == "skill" then
            return cmd.name:lower():match("^skill:(.+)$")
        end
    end

    -- Pass 1: prefix matches on full name or skill short name
    for _, cmd in ipairs(commands) do
        backend_names[cmd.name] = true
        local lname = cmd.name:lower()
        local short = skill_short(cmd)
        if is_prefix(lname) or (short and is_prefix(short)) then
            seen[cmd.name] = true
            items[#items + 1] = make_item(cmd, false)
        end
    end
    for _, cmd in ipairs(local_commands) do
        if not seen[cmd.name] and not backend_names[cmd.name] then
            local lname = cmd.name:lower()
            local short = skill_short(cmd)
            if is_prefix(lname) or (short and is_prefix(short)) then
                seen[cmd.name] = true
                items[#items + 1] = make_item(cmd, false)
            end
        end
    end

    -- Pass 2: fuzzy matches on full name or skill short name
    for _, cmd in ipairs(commands) do
        if not seen[cmd.name] then
            local lname = cmd.name:lower()
            local short = skill_short(cmd)
            if fuzzy_match_lower(lprefix, lname) or (short and fuzzy_match_lower(lprefix, short)) then
                items[#items + 1] = make_item(cmd, true)
            end
        end
    end
    for _, cmd in ipairs(local_commands) do
        if not seen[cmd.name] and not backend_names[cmd.name] then
            local lname = cmd.name:lower()
            local short = skill_short(cmd)
            if fuzzy_match_lower(lprefix, lname) or (short and fuzzy_match_lower(lprefix, short)) then
                items[#items + 1] = make_item(cmd, true)
            end
        end
    end

    return items
end

return M
