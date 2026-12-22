--- Resume picker layout: partitions `:PiResume` sessions by checkout.
---
--- Pure module (no picker, no git, no session state): feed it the collected
--- `pi.SessionSelectItem` list and it decides every row — grouping, ordering
--- and filtering. Both picker backends (telescope and `vim.ui.select`) render
--- the rows this module returns, so they can never drift apart.
---
--- Below the partition threshold the list stays exactly the historical flat
--- one (`<date>  <label>` rows in the incoming order); from two partitions up
--- each checkout gets a title row and its sessions follow underneath. The
--- threshold always counts the **unfiltered** partitions, so typing a query
--- never changes the layout mid-pick.
---
--- Query semantics (the query is trimmed and lower-cased; plain substring
--- matching, no patterns or fuzzy matching):
--- * Partition display/search name: the worktree name for linked worktrees,
---   the resolved repository name for the main checkout. Name tiers: 0 exact,
---   1 prefix, 2 occurrence right after one of `- _ . /` or a space, 3 plain
---   substring. A linked worktree also matches at tier 4 on its normalized
---   checkout path when the query contains `/`, and on its directory basename
---   when that basename differs from the worktree name. The best (smallest)
---   tier wins.
--- * Session search label: `session.name` when non-empty, else
---   `session.first_message` when non-empty, else `(empty)`, ranked with the
---   same tiers 0-3. The row's date prefix is never searched.
--- * A partition whose group tier matched keeps **all** its sessions (class 0,
---   relevance = group tier), newest first. Otherwise only sessions whose
---   label matched survive (class 1, relevance = best session tier), sorted
---   by session tier and then newest. Partitions with no surviving session are
---   omitted.
--- * Matching groups order by class, relevance, current checkout (tie-break
---   only), unfiltered newest session, title and key. Below the threshold the
---   flat list keeps incoming order and filters by either match kind.
---
--- With an empty query the historical ordering is preserved: partitions are
--- ordered by their newest session, except for the **current checkout** — the
--- one the calling session (or Neovim) runs in, fed in through `opts.current`
--- — which always comes first.

--- Checkout the picker treats as "current": the directory the calling session
--- runs in, plus the main checkout root of its repository (a linked worktree's
--- own root is in its path, the main checkout's is not).
---@class pi.ResumeAnchor
---@field cwd? string Directory the current session (or Neovim) runs in
---@field repo_root? string Main checkout root of `cwd`'s repository

---@class pi.ResumeRow
---@field kind "group"|"session"
---@field partition string Absolute checkout path, or "main" for the main checkout
---@field title? string Group title (only for `kind == "group"`)
---@field worktree? boolean The group title belongs to a linked worktree
---@field item? pi.SessionSelectItem Session behind a session row
---@field text string Display text

local M = {}

local MAIN_PARTITION = "main"
local WORKTREE_ICON = "󰙅 "
--- Distinct partitions needed before the list is split into groups.
local DEFAULT_THRESHOLD = 2

--- Row text for one session: `<date>  <name|first message|(empty)>`.
--- A header-only `_pending` session renders a single ellipsis until the
--- background metadata fill lands, instead of claiming it is empty.
---@param session pi.ResumeSessionInfo
---@return string
function M.format_session(session)
    local date = session.timestamp:match("^(%d%d%d%d%-%d%d%-%d%d)") or session.timestamp
    local label = session.name
        or (session.first_message ~= "" and session.first_message or (session._pending and "…" or "(empty)"))
    return date .. "  " .. label
end

--- Normalized checkout path used as the partition key.
---@param path any
---@return string?
local function normalize_path(path)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    local normalized = path
    if vim and vim.fs and type(vim.fs.normalize) == "function" then
        local ok, result = pcall(vim.fs.normalize, path)
        if ok and type(result) == "string" and result ~= "" then
            normalized = result
        end
    end
    -- Trailing slashes would split one checkout into two partitions.
    normalized = normalized:gsub("/+$", "")
    return normalized ~= "" and normalized or nil
end

---@param path string
---@return string
local function basename(path)
    local name = path:gsub("/+$", ""):match("([^/]+)$")
    return name ~= nil and name ~= "" and name or path
end

--- Worktree metadata of a picker item. `:PiResume` items carry the info table
--- in `worktree` (the resume target), so accept both spellings.
---@param item pi.SessionSelectItem
---@return table?
local function worktree_info_of(item)
    if type(item.worktree_info) == "table" then
        return item.worktree_info
    end
    return type(item.worktree) == "table" and item.worktree or nil
end

--- Display name of the main checkout: the caller's repo name, else the
--- repository root named by a worktree record, else Neovim's cwd.
---@param items pi.SessionSelectItem[]
---@param repo_name? string
---@return string
local function resolve_repo_name(items, repo_name)
    if type(repo_name) == "string" and repo_name ~= "" then
        return repo_name
    end
    for _, item in ipairs(items) do
        local info = type(item) == "table" and worktree_info_of(item) or nil
        local root = info and normalize_path(info.repo_root) or nil
        if root then
            return basename(root)
        end
    end
    local cwd = normalize_path(vim.fn.getcwd())
    return cwd and basename(cwd) or MAIN_PARTITION
end

---@class pi.ResumePartition
---@field key string
---@field title string
---@field worktree boolean
---@field name? string Worktree name (nil for the main checkout)
---@field newest number Newest `modified` in the partition (unfiltered)
---@field items pi.SessionSelectItem[]

--- Is `path` the checkout `root` itself, or somewhere inside it?
---@param path string Normalized path
---@param root string Normalized checkout root
---@return boolean
local function within(path, root)
    return path == root or path:sub(1, #root + 1) == root .. "/"
end

--- Partition key of the current checkout: the linked worktree the anchor lives
--- in (the longest match wins, so a path nested deeper still resolves to its
--- own checkout), else the main checkout when the anchor sits anywhere in the
--- repository. nil when the anchor is outside every listed checkout.
---@param partitions pi.ResumePartition[]
---@param anchor string? Normalized current directory
---@param repo_root string? Normalized main checkout root
---@return string?
local function current_partition_key(partitions, anchor, repo_root)
    if not anchor then
        return nil
    end
    local best = nil
    for _, partition in ipairs(partitions) do
        if partition.key ~= MAIN_PARTITION and within(anchor, partition.key) then
            if not best or #partition.key > #best then
                best = partition.key
            end
        end
    end
    if best then
        return best
    end
    if repo_root and within(anchor, repo_root) then
        return MAIN_PARTITION
    end
    return nil
end

--- Partition an item belongs to: its checkout path, or "main".
---@param item pi.SessionSelectItem
---@param repo_name string
---@return string key
---@return string title
---@return boolean worktree
---@return string? name
local function partition_of(item, repo_name)
    local info = worktree_info_of(item)
    -- `kind == "main"` (or no path at all) means the main checkout: an item
    -- that only remembers the worktree *name* cannot be partitioned by path.
    if not info or info.kind == "main" then
        return MAIN_PARTITION, repo_name, false, nil
    end
    local path = normalize_path(info.path)
    if not path then
        return MAIN_PARTITION, repo_name, false, nil
    end
    local wname = info.name
    local name = (type(wname) == "string" and wname ~= "") and wname or basename(path)
    return path, WORKTREE_ICON .. name, true, name
end

--- Newest first, stable tiebreak on the session file so equal mtimes (a
--- second-resolution `getftime`) never reorder between renders.
---@param a pi.SessionSelectItem
---@param b pi.SessionSelectItem
---@return boolean
local function newer(a, b)
    local am = tonumber(a.session.modified) or 0
    local bm = tonumber(b.session.modified) or 0
    if am ~= bm then
        return am > bm
    end
    return tostring(a.file) < tostring(b.file)
end

--- Characters that start a word segment for tier-2 matches.
local SEGMENT_BOUNDARY = {
    ["-"] = true,
    ["_"] = true,
    ["."] = true,
    ["/"] = true,
    [" "] = true,
}

--- Rank how a lower-cased string matches a non-empty lower-cased query.
---@param name string Lower-cased haystack
---@param needle string Non-empty lower-cased needle
---@return integer? tier 0 exact, 1 prefix, 2 word-segment boundary, 3 substring, nil no match
local function name_tier(name, needle)
    if needle == "" then
        return nil
    end
    if name == needle then
        return 0
    end
    if name:sub(1, #needle) == needle then
        return 1
    end
    local start = 1
    while true do
        local idx = name:find(needle, start, true)
        if not idx then
            break
        end
        if idx > 1 and SEGMENT_BOUNDARY[name:sub(idx - 1, idx - 1)] then
            return 2
        end
        start = idx + 1
    end
    if name:find(needle, 1, true) then
        return 3
    end
    return nil
end

--- Search label of a session: non-empty name, else non-empty first message,
--- else `(empty)`. A header-only `_pending` session uses `…` while loading, so
--- a query does not match `(empty)` before the fill lands. The date prefix of
--- the rendered row is not searched.
---@param session pi.ResumeSessionInfo
---@return string
local function session_label(session)
    if type(session.name) == "string" and session.name ~= "" then
        return session.name
    end
    if type(session.first_message) == "string" and session.first_message ~= "" then
        return session.first_message
    end
    if session._pending then
        return "…"
    end
    return "(empty)"
end

--- Display/search name of a partition: the worktree name for linked
--- worktrees, the resolved repository name for the main checkout.
---@param partition pi.ResumePartition
---@param repo_name string
---@return string
local function partition_search_name(partition, repo_name)
    if partition.worktree then
        return partition.name or repo_name
    end
    return repo_name
end

--- Best match tier for a partition's group: its name (0-3), plus a linked
--- worktree's path (when the needle contains `/`) and directory basename
--- (when it differs from the worktree name) at tier 4. The main checkout has
--- no path/alias match.
---@param partition pi.ResumePartition
---@param repo_name string
---@param needle string Non-empty lower-cased needle
---@return integer?
local function group_tier(partition, repo_name, needle)
    local best = name_tier(partition_search_name(partition, repo_name):lower(), needle)
    if not partition.worktree then
        return best
    end
    local alias_tier = nil
    local path = partition.key
    if needle:find("/", 1, true) ~= nil and path:lower():find(needle, 1, true) ~= nil then
        alias_tier = 4
    end
    local base = basename(path)
    if base ~= partition.name and base:lower():find(needle, 1, true) ~= nil then
        alias_tier = 4
    end
    if alias_tier ~= nil and (best == nil or alias_tier < best) then
        return alias_tier
    end
    return best
end

--- Is `key` the current checkout? `current_key` is nil when unknown.
---@param key string
---@param current_key string?
---@return boolean
local function is_current(key, current_key)
    return current_key ~= nil and key == current_key
end

---@class pi.ResumeGroupCandidate
---@field partition pi.ResumePartition
---@field class integer 0 = partition name/path match, 1 = session label match only
---@field relevance integer Best (smallest) match tier in the group
---@field entries { item: pi.SessionSelectItem, text: string, tier?: integer }[]

--- Build the picker rows for the collected resume items.
---@param items pi.SessionSelectItem[]
---@param opts? { query?: string, repo_name?: string, threshold?: integer, current?: pi.ResumeAnchor }
---@return pi.ResumeRow[] rows Rows in display order (group rows are inert)
---@return integer partition_count Distinct partitions in the unfiltered set
function M.rows(items, opts)
    opts = opts or {}
    local repo_name = resolve_repo_name(items, opts.repo_name)
    local threshold = tonumber(opts.threshold) or DEFAULT_THRESHOLD
    local raw_query = type(opts.query) == "string" and opts.query or ""
    local query = raw_query:match("^%s*(.-)%s*$") or ""
    local needle = query:lower()
    local empty_query = needle == ""
    local current = type(opts.current) == "table" and opts.current or nil
    local anchor = current and normalize_path(current.cwd) or nil
    local repo_root = current and normalize_path(current.repo_root) or nil

    ---@type pi.ResumePartition[]
    local partitions = {}
    ---@type table<string, pi.ResumePartition>
    local by_key = {}
    --- Session rows in the incoming order, for the flat (below-threshold) list.
    ---@type { row: pi.ResumeRow }[]
    local flat = {}

    for _, item in ipairs(items) do
        if type(item) == "table" and type(item.session) == "table" then
            local key, title, worktree, name = partition_of(item, repo_name)
            local partition = by_key[key]
            if not partition then
                partition = { key = key, title = title, worktree = worktree, name = name, newest = 0, items = {} }
                by_key[key] = partition
                partitions[#partitions + 1] = partition
            end
            partition.items[#partition.items + 1] = item
            local modified = tonumber(item.session.modified) or 0
            if modified > partition.newest then
                partition.newest = modified
            end
            flat[#flat + 1] = {
                row = { kind = "session", partition = key, item = item, text = M.format_session(item.session) },
            }
        end
    end

    local partition_count = #partitions
    ---@type pi.ResumeRow[]
    local rows = {}

    if partition_count < threshold then
        -- Historical flat list: no group rows, incoming order, unchanged text.
        if empty_query then
            for _, entry in ipairs(flat) do
                rows[#rows + 1] = entry.row
            end
            return rows, partition_count
        end
        ---@type table<string, integer?>
        local tiers = {}
        for _, partition in ipairs(partitions) do
            tiers[partition.key] = group_tier(partition, repo_name, needle)
        end
        for _, entry in ipairs(flat) do
            local row = entry.row
            local group_matches = tiers[row.partition] ~= nil
            local session_matches = name_tier(session_label(row.item.session):lower(), needle) ~= nil
            if group_matches or session_matches then
                rows[#rows + 1] = row
            end
        end
        return rows, partition_count
    end

    local current_key = current_partition_key(partitions, anchor, repo_root)

    if empty_query then
        -- Historical grouped list: current checkout pinned first, then newest,
        -- title and key; sessions within a group keep newest-first order.
        table.sort(partitions, function(a, b)
            local a_current = is_current(a.key, current_key)
            local b_current = is_current(b.key, current_key)
            if a_current ~= b_current then
                return a_current
            end
            if a.newest ~= b.newest then
                return a.newest > b.newest
            end
            if a.title ~= b.title then
                return a.title < b.title
            end
            return a.key < b.key
        end)

        for _, partition in ipairs(partitions) do
            local surviving = {}
            for _, item in ipairs(partition.items) do
                surviving[#surviving + 1] = { item = item, text = M.format_session(item.session) }
            end
            if #surviving > 0 then
                table.sort(surviving, function(a, b)
                    return newer(a.item, b.item)
                end)
                rows[#rows + 1] = {
                    kind = "group",
                    partition = partition.key,
                    title = partition.title,
                    worktree = partition.worktree,
                    text = partition.title,
                }
                for _, entry in ipairs(surviving) do
                    rows[#rows + 1] = {
                        kind = "session",
                        partition = partition.key,
                        item = entry.item,
                        text = entry.text,
                    }
                end
            end
        end
        return rows, partition_count
    end

    ---@type pi.ResumeGroupCandidate[]
    local candidates = {}
    for _, partition in ipairs(partitions) do
        local tier = group_tier(partition, repo_name, needle)
        local entries = {}
        local class
        local relevance
        if tier ~= nil then
            class = 0
            relevance = tier
            for _, item in ipairs(partition.items) do
                entries[#entries + 1] = { item = item, text = M.format_session(item.session) }
            end
            table.sort(entries, function(a, b)
                return newer(a.item, b.item)
            end)
        else
            class = 1
            for _, item in ipairs(partition.items) do
                local session_tier = name_tier(session_label(item.session):lower(), needle)
                if session_tier ~= nil then
                    entries[#entries + 1] = {
                        item = item,
                        text = M.format_session(item.session),
                        tier = session_tier,
                    }
                    if relevance == nil or session_tier < relevance then
                        relevance = session_tier
                    end
                end
            end
            if #entries > 0 then
                table.sort(entries, function(a, b)
                    if a.tier ~= b.tier then
                        return a.tier < b.tier
                    end
                    return newer(a.item, b.item)
                end)
            end
        end
        if #entries > 0 and relevance ~= nil then
            candidates[#candidates + 1] = {
                partition = partition,
                class = class,
                relevance = relevance,
                entries = entries,
            }
        end
    end

    table.sort(candidates, function(a, b)
        if a.class ~= b.class then
            return a.class < b.class
        end
        if a.relevance ~= b.relevance then
            return a.relevance < b.relevance
        end
        local a_current = is_current(a.partition.key, current_key)
        local b_current = is_current(b.partition.key, current_key)
        if a_current ~= b_current then
            return a_current
        end
        if a.partition.newest ~= b.partition.newest then
            return a.partition.newest > b.partition.newest
        end
        if a.partition.title ~= b.partition.title then
            return a.partition.title < b.partition.title
        end
        return a.partition.key < b.partition.key
    end)

    for _, candidate in ipairs(candidates) do
        local partition = candidate.partition
        rows[#rows + 1] = {
            kind = "group",
            partition = partition.key,
            title = partition.title,
            worktree = partition.worktree,
            text = partition.title,
        }
        for _, entry in ipairs(candidate.entries) do
            rows[#rows + 1] = {
                kind = "session",
                partition = partition.key,
                item = entry.item,
                text = entry.text,
            }
        end
    end

    return rows, partition_count
end

return M
