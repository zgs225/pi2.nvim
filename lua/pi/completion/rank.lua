--- Ranking primitives for @-mention completion: a boundary-aware match score,
--- the memoised path/basename/dir index for one cache generation, and a bounded
--- best-first top-k window.
---
--- Pure Lua on purpose — no Neovim API, no `require`, no config read — so the
--- numbers that decide the popup order are pinned by a plain unit spec.

local M = {}

--- Base score for every matched query byte.
M.SCORE_MATCH = 16
--- Bonus when the match starts the path or follows a "/".
M.BONUS_SEP = 8
--- Bonus when the match follows "-", "_" or a space.
M.BONUS_WORD = 6
--- Bonus for a lowercase→uppercase step ("Config" in "PiConfig").
M.BONUS_CAMEL = 5
--- Bonus when the match follows ".".
M.BONUS_DOT = 4
--- Bonus for a match directly after the previous match.
M.BONUS_CONSECUTIVE = 4
--- The first matched byte's bonus is multiplied by this.
M.FIRST_CHAR_MULT = 2
--- Penalty for opening a gap between two matches.
M.GAP_START = 3
--- Extra penalty per additional byte inside that gap.
M.GAP_EXTENSION = 1
--- Bonus for a hit found in the basename alone ("init.lua" for "init").
M.NAME_BONUS = 24
--- Bonus that REPLACES `NAME_BONUS` when the basename equals the needle.
M.NAME_EXACT = 72

---@class pi.CompletionRankEntry
---@field path string candidate path (a directory path keeps its trailing "/")
---@field score integer rank score, higher is better

---@class pi.CompletionRankSet
---@field paths string[] candidate paths in cache order
---@field lower string[] `paths[i]:lower()`
---@field names string[] basename of `paths[i]` in original case (no trailing "/")
---@field lnames string[] `names[i]:lower()`
---@field bstart integer[] 0-based byte offset of `names[i]` inside `paths[i]`

---@class pi.CompletionRankMemo
---@field files pi.CompletionRankSet the cached project files
---@field dirs pi.CompletionRankSet every directory prefix of those files

--- Boundary bonus for one matched byte.
---@param original string the ORIGINAL-case haystack (camel detection needs it)
---@param idx0 integer 0-based byte index of the matched byte inside `original`
---@param byte integer? the matched byte
---@return integer
local function boundary_bonus(original, idx0, byte)
    if idx0 == 0 then
        return M.BONUS_SEP
    end
    local prev = original:byte(idx0)
    if not prev then
        return 0 -- `off` points past `original`: the caller's slice disagrees, do not crash
    end
    if prev == 47 then -- "/"
        return M.BONUS_SEP
    end
    if prev == 45 or prev == 95 or prev == 32 then -- "-", "_", " "
        return M.BONUS_WORD
    end
    if prev == 46 then -- "."
        return M.BONUS_DOT
    end
    if prev >= 97 and prev <= 122 and byte and byte >= 65 and byte <= 90 then
        return M.BONUS_CAMEL
    end
    return 0
end

--- True when byte `idx0` of `original` starts the string or follows a separator
--- ("-", "_", " " and "." count as separators here, like in `boundary_bonus`).
---@param original string the ORIGINAL-case haystack
---@param idx0 integer 0-based byte index of a matched byte
---@return boolean
local function at_boundary(original, idx0)
    if idx0 == 0 then
        return true
    end
    local prev = original:byte(idx0)
    -- "/", "-", "_", " ", "."
    return prev == 47 or prev == 45 or prev == 95 or prev == 32 or prev == 46
end

--- Score `query` against `target`, or nil when it is not a subsequence.
---
--- `target` is the haystack actually scanned (already lowercased when the query
--- is case-insensitive); `original` is the original-case path the bonus rules
--- read; `off` is the 0-based byte offset of `target` inside `original`, so
--- `target` may be just the basename of a longer path.
---
--- Two alignments are tried and the better one wins. The forward pass anchors on
--- the EARLIEST occurrence of the first query byte and then takes the next match
--- for every following byte: that anchor is optimal for EXISTENCE (if any
--- alignment completes, this one does), but not for SCORE, because the earliest
--- anchor is not necessarily on a boundary — "lua/pi/init.lua" scores 68 while the
--- slash-anchored run inside it earns 92. The backwards pass recovers exactly
--- those boundary-anchored alignments: it matches the last query byte on its LAST
--- occurrence and walks leftwards, so a run that lines up with a "/" (or any
--- other separator) is found even when the naive scan had to open a gap to reach it.
--- This is two greedy alignments, not an exhaustive search: it repairs the common
--- greedy failures (a boundary-anchored run the earliest anchor hides), not every
--- constructed one.
---
--- Cost: both anchors reject with one C-speed `find`, so a missing first or last
--- byte never enters a Lua byte loop; the backwards pass is a second scan of at
--- most `tlen` bytes (<= 2x the forward pass) and is skipped whenever the forward
--- alignment is already gap-free and boundary-anchored.
---@param target string haystack to scan
---@param original string original-case path `target` belongs to
---@param off integer 0-based byte offset of `target` inside `original`
---@param query string needle (lowercased by the caller when insensitive)
---@return integer? score, nil when there is no match
function M.score(target, original, off, query)
    local qlen = #query
    local tlen = #target
    if qlen == 0 or tlen == 0 or qlen > tlen then
        return nil
    end

    local anchor = target:find(query:sub(1, 1), 1, true)
    if not anchor then
        return nil
    end
    -- The last byte is the backwards pass's anchor: reject a needle whose tail
    -- never occurs here, so neither direction falls through to a byte loop.
    if qlen > 1 and not target:find(query:sub(qlen, qlen), 1, true) then
        return nil
    end

    local first_idx0 = anchor + off - 1
    local score = M.SCORE_MATCH
        + boundary_bonus(original, first_idx0, original:byte(first_idx0 + 1)) * M.FIRST_CHAR_MULT

    local prev_ti = anchor
    local gap_free = true
    for qi = 2, qlen do
        local wanted = query:byte(qi)
        local found = nil
        for ti = prev_ti + 1, tlen do
            if target:byte(ti) == wanted then
                found = ti
                break
            end
        end
        if not found then
            return nil
        end

        local idx0 = found + off - 1
        score = score + M.SCORE_MATCH + boundary_bonus(original, idx0, original:byte(idx0 + 1))

        local gap = found - prev_ti - 1
        if gap == 0 then
            score = score + M.BONUS_CONSECUTIVE
        else
            gap_free = false
            score = score - (M.GAP_START + (gap - 1) * M.GAP_EXTENSION)
        end
        prev_ti = found
    end

    -- Fast path: the needle matched as one contiguous run anchored at the start of
    -- the path or right after a separator. Re-deriving that alignment backwards
    -- usually lands on the same hits, so the second scan is skipped — this is the
    -- shape most queries produce, and skipping it is what keeps the two-pass cost
    -- off the hot path. Two residuals are accepted deliberately: a run anchored on
    -- "-", "_" " " or "." earns less than one anchored on a "/", and a later hit
    -- can trade a one-byte gap for a bigger boundary bonus ("a//" for "a/" scores
    -- 52 here, 53 on the shifted alignment). Both need the same needle to line up
    -- at two different separator sites; catching them would cost the extra scan on
    -- every ordinary hit.
    if gap_free and at_boundary(original, first_idx0) then
        return score
    end

    -- Backwards pass: greedy from the LAST query byte, right to left. Each hit is
    -- scored at its own position with the same bonus table, and the gap to the
    -- hit already placed on its right is charged the same way.
    local back_score = 0
    local later_ti = nil
    local first_ti = nil
    local qi = qlen
    local wanted = query:byte(qi)
    for ti = tlen, 1, -1 do
        if target:byte(ti) == wanted then
            local idx0 = ti + off - 1
            back_score = back_score + M.SCORE_MATCH + boundary_bonus(original, idx0, original:byte(idx0 + 1))
            if later_ti then
                local gap = later_ti - ti - 1
                if gap == 0 then
                    back_score = back_score + M.BONUS_CONSECUTIVE
                else
                    back_score = back_score - (M.GAP_START + (gap - 1) * M.GAP_EXTENSION)
                end
            end
            later_ti = ti
            first_ti = ti
            qi = qi - 1
            if qi == 0 then
                break
            end
            wanted = query:byte(qi)
        end
    end

    if qi == 0 and first_ti then
        -- `first_ti` is the leftmost hit, i.e. the first one in reading order: it
        -- carries the doubled start bonus, like the forward pass's anchor.
        local first = first_ti + off - 1
        back_score = back_score + boundary_bonus(original, first, original:byte(first + 1))
    end

    if back_score > score then
        return back_score
    end
    return score
end

--- Smart-case: a query with any uppercase byte matches case-sensitively.
---@param query string typed text
---@return boolean sensitive whether matching is case-sensitive
---@return string needle the string to match with
function M.needle(query)
    local sensitive = query ~= query:lower()
    return sensitive, sensitive and query or query:lower()
end

--- 0-based byte offset of the basename inside `path`.
---
--- A directory path keeps its trailing "/", which is stripped first so the
--- basename is the last segment in both cases.
---@param path string
---@return integer
local function basename_start(path)
    local trimmed = path
    if trimmed:sub(-1) == "/" then
        trimmed = trimmed:sub(1, -2)
    end
    -- `()` captures the 1-based index of the "/", which is exactly the 0-based
    -- offset of the byte after it — the basename start.
    return trimmed:match(".*()/") or 0
end

---@class pi.CompletionRankBuilder
---@field set pi.CompletionRankSet
---@field count integer

--- Append one candidate to the set being built.
---@param builder pi.CompletionRankBuilder
---@param path string
local function set_add(builder, path)
    local set = builder.set
    local start = basename_start(path)
    local stop = #path
    if stop > start and path:byte(stop) == 47 then
        stop = stop - 1
    end
    local name = path:sub(start + 1, stop)

    local i = builder.count + 1
    builder.count = i
    set.paths[i] = path
    set.lower[i] = path:lower()
    set.names[i] = name
    set.lnames[i] = name:lower()
    set.bstart[i] = start
end

---@return pi.CompletionRankBuilder
local function new_builder()
    ---@type pi.CompletionRankSet
    local set = { paths = {}, lower = {}, names = {}, lnames = {}, bstart = {} }
    return { set = set, count = 0 }
end

--- Every directory prefix of `files`, slash included, deduplicated, in
--- first-seen order ("lua/pi/init.lua" yields "lua/" then "lua/pi/").
---@param files string[]
---@return string[]
local function dir_prefixes(files)
    local out = {}
    local seen = {}
    for _, path in ipairs(files) do
        local from = 1
        while true do
            local slash = path:find("/", from, true)
            if not slash then
                break
            end
            local dir = path:sub(1, slash)
            if not seen[dir] then
                seen[dir] = true
                out[#out + 1] = dir
            end
            from = slash + 1
        end
    end
    return out
end

--- @type table<string[], pi.CompletionRankMemo>
local memo_cache = setmetatable({}, { __mode = "k" })

--- Parallel path/basename/dir index for one project file list.
---
--- Memoised weakly on the `files` table's identity: FilesCache rebuilds its
--- array on every refresh, so the index is computed once per cache generation
--- and collected with the array it belongs to.
---@param files string[]
---@return pi.CompletionRankMemo
function M.memo(files)
    local cached = memo_cache[files]
    if cached then
        return cached
    end

    local file_builder = new_builder()
    for _, path in ipairs(files) do
        set_add(file_builder, path)
    end

    local dir_builder = new_builder()
    for _, dir in ipairs(dir_prefixes(files)) do
        set_add(dir_builder, dir)
    end

    ---@type pi.CompletionRankMemo
    local memo = { files = file_builder.set, dirs = dir_builder.set }
    memo_cache[files] = memo
    return memo
end

--- True when entry `a` ranks worse than `b`: lower score, then a LONGER path,
--- then a lexicographically greater path — so a tie falls to the shortest,
--- alphabetically first candidate.
---@param a pi.CompletionRankEntry
---@param b pi.CompletionRankEntry
---@return boolean
local function worse(a, b)
    if a.score ~= b.score then
        return a.score < b.score
    end
    local la, lb = #a.path, #b.path
    if la ~= lb then
        return la > lb
    end
    return a.path > b.path
end

--- Bounded best-first window over (path, score) candidates.
---
--- A binary min-heap whose ROOT is the worst entry currently kept, so the
--- per-candidate cost is O(log capacity) and only the final `list()` sorts.
---@class pi.CompletionRankTop
---@field capacity integer maximum number of kept entries
---@field _heap pi.CompletionRankEntry[] heap of kept entries, worst at the root
---@field _n integer number of kept entries
local Top = {}
Top.__index = Top

--- Offer one candidate to the window; it is dropped when `capacity` better
--- candidates are already kept.
---@param path string
---@param score integer
function Top:push(path, score)
    if self.capacity < 1 then
        return
    end

    local heap = self._heap
    local n = self._n

    if n < self.capacity then
        ---@type pi.CompletionRankEntry
        local entry = { path = path, score = score }
        n = n + 1
        self._n = n
        heap[n] = entry
        -- Sift up: the parent must stay worse than the child.
        local i = n
        while i > 1 do
            local parent = math.floor(i / 2)
            if not worse(heap[i], heap[parent]) then
                break
            end
            heap[i], heap[parent] = heap[parent], heap[i]
            i = parent
        end
        return
    end

    -- The window is full, so the root is the worst entry kept. Beating it needs a
    -- strictly higher score, or an equal score on a shorter/earlier path
    -- (`worse` is the tie-break), so a strictly lower score is a certain loss:
    -- reject it before allocating its candidate table.
    if score < heap[1].score then
        return
    end

    ---@type pi.CompletionRankEntry
    local entry = { path = path, score = score }
    if not worse(heap[1], entry) then
        return -- the window already holds `capacity` entries at least this good
    end

    heap[1] = entry
    -- Sift down: keep the worst entry at the root.
    local i = 1
    while true do
        local left = i * 2
        if left > n then
            break
        end
        local pick = left
        local right = left + 1
        if right <= n and worse(heap[right], heap[left]) then
            pick = right
        end
        if not worse(heap[pick], heap[i]) then
            break
        end
        heap[i], heap[pick] = heap[pick], heap[i]
        i = pick
    end
end

--- True once the window holds `capacity` entries (always true at capacity 0).
---@return boolean
function Top:full()
    return self._n >= self.capacity
end

--- Kept entries, best first.
---@return pi.CompletionRankEntry[]
function Top:list()
    local out = {}
    for i = 1, self._n do
        out[i] = self._heap[i]
    end
    table.sort(out, function(a, b)
        return worse(b, a)
    end)
    return out
end

--- A window that keeps the best `capacity` candidates. `capacity < 1` keeps
--- nothing, so every push is a no-op.
---@param capacity integer
---@return pi.CompletionRankTop
function M.top(capacity)
    return setmetatable({ capacity = capacity, _heap = {}, _n = 0 }, Top)
end

return M
