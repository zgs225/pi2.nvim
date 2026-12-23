--- Persistent per-directory cache of session metadata for `pi.sessions.history`.
--
-- WHY THIS EXISTS: `:PiResume` lists the sessions of the cwd *and* of every
-- worktree, and a cold `History.list` runs `History.parse` over every transcript
-- just to learn its header id, its first user message and its latest
-- `session_info` name. On a long-lived machine that is ~1.4 k files / ~930 MB and
-- 1.6-2 s per resume — for metadata that almost never changes between two
-- listings. This module keeps the parsed metadata in one JSON file per sessions
-- directory and validates it against a stat fingerprint (`mtime.sec`,
-- `mtime.nsec`, `size`, `ctime.sec`, `ctime.nsec`), so a warm listing is a glob
-- plus one `fs_stat` per file plus ONE JSON decode, and only a file that really
-- changed is parsed again.
--
-- Constraints, all of them from the startup budget (`AGENTS.md`
-- § *Startup cost is a hard budget*):
--   * `load()` is one file read + one `vim.json.decode` per directory, issued
--     once per directory (handles are memoized), never once per file.
--   * Nothing here opens a transcript, calls `git` or spawns a process.
--   * `History.parse` keeps its exact semantics and its exact cost — the cache is
--     consulted by `History.list` / `History.list_fast`, and `parse` stays a
--     plain module field that tests stub.
--   * Cache I/O is best effort. A corrupt, unreadable or read-only cache degrades
--     to the cold path; it never throws, notifies or blocks a resume.
--
-- File layout, `<base_dir()>/<sha256(sessions dir):32>.json`:
--
--   { version = 1,
--     dir = <sessions directory>,
--     entries = { [<absolute .jsonl path>] = { fp = { mtime.sec, mtime.nsec, size, ctime.sec, ctime.nsec },
--                                            info = { id, timestamp, modified, first_message, name, cwd } } },
--     children = { manifest = <absolute manifest path>, fp = { … 5 fields … }, ids = { <sorted child ids> } } }
--
-- `children` is optional (older caches do not have it) and holds a derived value:
-- the set of session ids a workspace's `.pi2-subsessions.json` records as
-- sub-sessions. `:PiResume` needs it to hide child transcripts, and deriving it
-- means decoding that whole manifest (~12 MB / ~70 ms per new Neovim process on
-- the author's tree), so it is cached under the same kind of stat fingerprint as
-- the per-file entries.

local M = {}

--- Schema version. A file written by another version is ignored and rebuilt: the
--- payload is a rebuildable cache, never user data worth migrating.
local VERSION = 1

--- Test hook override of the base directory; nil = the plugin cache convention.
---@type string?
local base_dir_override = nil

--- Loaded handles, memoized per sessions directory: listing one workspace twice
--- must not decode its cache file twice.
---@type table<string, pi.SessionHistoryCache>
local handles = {}

---@class pi.StatResult
---@field mtime? table `{ sec, nsec }` on luv; every field is guarded below
---@field ctime? table `{ sec, nsec }` on luv
---@field size? integer

--- Child-session ids derived from one workspace manifest.
---@class pi.SessionHistoryChildren
---@field manifest string manifest file the ids were derived from
---@field fp number[] fingerprint of that manifest (same 5 fields as an entry)
---@field ids table<string, true> child session id set

---@class pi.SessionHistoryCache
---@field dir string sessions directory this handle caches
---@field _entries table<string, { fp: number[], info: pi.SessionInfo }> path -> cached entry
---@field _children? pi.SessionHistoryChildren cached manifest-derived child ids
---@field _dirty boolean entries changed since the last successful save
local Cache = {}
Cache.__index = Cache

--- Metadata fields persisted per file. `path` is the entry's key and `_pending`
--- (a render-time flag) never describes a complete entry, so neither is stored.
---@param info pi.SessionInfo
---@return pi.SessionInfo stored metadata (normalized: no path, no _pending)
local function stored_info(info)
    return {
        id = type(info.id) == "string" and info.id or "",
        timestamp = type(info.timestamp) == "string" and info.timestamp or "",
        modified = tonumber(info.modified) or 0,
        first_message = type(info.first_message) == "string" and info.first_message or "",
        name = type(info.name) == "string" and info.name or nil,
        cwd = type(info.cwd) == "string" and info.cwd or nil,
    }
end

--- A FRESH `pi.SessionInfo` from stored metadata.
---
--- The copy is not defensive style: callers sort and may mutate the array they
--- get, and a table shared with the cache would leak that mutation into the next
--- listing of the same directory.
---@param stored pi.SessionInfo
---@param path string
---@return pi.SessionInfo
local function info_copy(stored, path)
    local copy = stored_info(stored)
    copy.path = path
    return copy
end

--- Stat fingerprint of a file, as a 5-element array (compact in JSON, compared
--- field by field below). Every field is optional in practice — a platform may
--- omit `nsec` — so a missing field is 0 instead of a nil that would make the
--- array sparse.
---@param stat pi.StatResult
---@return number[]
local function fingerprint(stat)
    local mtime = type(stat.mtime) == "table" and stat.mtime or {}
    local ctime = type(stat.ctime) == "table" and stat.ctime or {}
    return {
        tonumber(mtime.sec) or 0,
        tonumber(mtime.nsec) or 0,
        tonumber(stat.size) or 0,
        tonumber(ctime.sec) or 0,
        tonumber(ctime.nsec) or 0,
    }
end

---@param a number[]
---@param b number[]
---@return boolean
local function same_fingerprint(a, b)
    for i = 1, 5 do
        if a[i] ~= b[i] then
            return false
        end
    end
    return true
end

--- 8 hex chars of an integral accumulator (LuaJIT's `%x` wants an integer).
---@param value number
---@return string
local function hex_word(value)
    return string.format("%08x", math.floor(value % 4294967296))
end

--- Stable key for a directory path when `sha256()` is unavailable (the value
--- only has to be stable, not cryptographic). Two djb2 passes, pure arithmetic so
--- no extra module or bit-operator grammar is involved.
---@param text string
---@return string
local function fallback_hash(text)
    local h1, h2 = 5381, 52711
    for i = 1, #text do
        local byte = text:byte(i) or 0
        h1 = (h1 * 33 + byte) % 4294967296
        h2 = (h2 * 31 + byte + i) % 4294967296
    end
    return hex_word(h1) .. hex_word(h2) .. hex_word(h1 * 3 + #text) .. hex_word(h2 * 5 + #text)
end

--- 32 hex chars naming one sessions directory's cache file. The directory names
--- pi encodes are lossy and can exceed the filename limit, so the name is a hash.
---@param sessions_dir string
---@return string
local function path_hash(sessions_dir)
    local ok, sum = pcall(vim.fn.sha256, sessions_dir)
    if ok and type(sum) == "string" and #sum >= 32 then
        return sum:sub(1, 32)
    end
    return fallback_hash(sessions_dir)
end

--- A decoded fingerprint, normalized to 5 numbers — nil when the entry is
--- malformed, which is how a corrupt cache file loses only the bad rows.
---@param fp any
---@return number[]?
local function stored_fingerprint(fp)
    if type(fp) ~= "table" then
        return nil
    end
    local out = {}
    for i = 1, 5 do
        local value = tonumber(fp[i])
        if not value then
            return nil
        end
        out[i] = value
    end
    return out
end

--- Normalize a child-id collection into a set.
---
--- Accepts the set form the manifest walk produces (`{ [id] = true }`) and a
--- plain array of ids, and drops everything that is not a non-empty string — a
--- cache of derived data must never gain a `number` key from a malformed file.
---@param ids any
---@return table<string, true>
local function normalize_children(ids)
    local set = {}
    if type(ids) ~= "table" then
        return set
    end
    for key, value in pairs(ids) do
        local id = nil
        if type(key) == "string" and key ~= "" and value ~= false then
            id = key
        elseif type(value) == "string" and value ~= "" then
            id = value
        end
        if id then
            set[id] = true
        end
    end
    return set
end

--- The `children` section of the cache file, or nil when nothing is cached.
---
--- A sorted array rather than a JSON object: the ids are stable bytes either way,
--- but an object's key order is whatever the encoder emits, which makes the file
--- churn on every write.
---@param self pi.SessionHistoryCache
---@return table?
local function children_section(self)
    local children = self._children
    if not children then
        return nil
    end
    local ids = {}
    for id in pairs(children.ids) do
        ids[#ids + 1] = id
    end
    table.sort(ids)
    return { manifest = children.manifest, fp = children.fp, ids = ids }
end

--- Read the handle's cache file into its entry table.
--
-- Every failure mode — missing file, unreadable file, invalid JSON, another
-- version, another directory's payload, a malformed row — leaves the cache empty
-- (or the offending section out) instead of trusting anything, because a stale
-- name, message or child id is worse than a cold read.
---@param self pi.SessionHistoryCache
local function load_from_disk(self)
    local file = io.open(M.cache_path(self.dir), "r")
    if not file then
        return
    end
    local content = file:read("*a")
    file:close()
    if type(content) ~= "string" or content == "" then
        return
    end
    local ok, decoded = pcall(vim.json.decode, content)
    if not ok or type(decoded) ~= "table" then
        return
    end
    if decoded.version ~= VERSION or decoded.dir ~= self.dir or type(decoded.entries) ~= "table" then
        return
    end
    for path, entry in pairs(decoded.entries) do
        if type(path) == "string" and path ~= "" and type(entry) == "table" then
            local fp = stored_fingerprint(entry.fp)
            local info = entry.info
            if fp and type(info) == "table" and type(info.id) == "string" then
                self._entries[path] = { fp = fp, info = stored_info(info) }
            end
        end
    end
    -- Optional section: absent in a cache written before child ids were cached,
    -- and a malformed one loses only the children cache, never the entries.
    local children = decoded.children
    if type(children) == "table" and type(children.manifest) == "string" and children.manifest ~= "" then
        local fp = stored_fingerprint(children.fp)
        if fp then
            self._children = { manifest = children.manifest, fp = fp, ids = normalize_children(children.ids) }
        end
    end
end

-- ---------------------------------------------------------------------------
-- Cache handle
-- ---------------------------------------------------------------------------

--- Cached metadata for one file, when the fingerprint still matches.
---
--- `stat` is passed in by the caller so one listing stat()s each file once; a
--- nil stat (a file that vanished between the glob and now) is a miss and costs
--- no cache read at all.
---@param path string
---@param stat pi.StatResult?
---@return pi.SessionInfo? fresh copy carrying `path`, nil on miss
function Cache:get(path, stat)
    if not stat then
        return nil
    end
    local entry = self._entries[path]
    if not entry or type(entry.fp) ~= "table" or type(entry.info) ~= "table" then
        return nil
    end
    if not same_fingerprint(entry.fp, fingerprint(stat)) then
        return nil
    end
    return info_copy(entry.info, path)
end

--- Store one parsed file's metadata under its current fingerprint.
---@param path string
---@param stat pi.StatResult
---@param info pi.SessionInfo
function Cache:put(path, stat, info)
    self._entries[path] = { fp = fingerprint(stat), info = stored_info(info) }
    self._dirty = true
end

--- Cached child-session ids of a workspace manifest, when still current.
---
--- `:PiResume` hides sub-session transcripts from the picker, and answering "is
--- this id a child" used to mean decoding the workspace's whole
--- `.pi2-subsessions.json`. The derived set is a function of the manifest file,
--- so it is validated under the same stat fingerprint as the per-file entries.
---@param manifest_path string manifest file the ids were derived from
---@param stat pi.StatResult? its `fs_stat` (nil = no answer)
---@return table<string, true>? a fresh set, nil on miss/shortcut
function Cache:get_children(manifest_path, stat)
    if not stat or type(manifest_path) ~= "string" or manifest_path == "" then
        return nil
    end
    local children = self._children
    if not children or children.manifest ~= manifest_path then
        return nil
    end
    if not same_fingerprint(children.fp, fingerprint(stat)) then
        return nil
    end
    local out = {}
    for id in pairs(children.ids) do
        out[id] = true
    end
    return out
end

--- Store the child-session ids derived from a workspace manifest.
---@param manifest_path string manifest file the ids were derived from
---@param stat pi.StatResult its `fs_stat`
---@param ids table<string, true>|string[] child session ids (set or array)
function Cache:put_children(manifest_path, stat, ids)
    if type(manifest_path) ~= "string" or manifest_path == "" or not stat then
        return
    end
    self._children = { manifest = manifest_path, fp = fingerprint(stat), ids = normalize_children(ids) }
    self._dirty = true
end

--- Drop entries whose file is no longer there.
---@param present table<string, boolean> path -> true, from the fresh glob
function Cache:prune(present)
    local removed = false
    for path in pairs(self._entries) do
        if not present[path] then
            self._entries[path] = nil
            removed = true
        end
    end
    if removed then
        self._dirty = true
    end
end

---@return boolean
function Cache:is_dirty()
    return self._dirty
end

--- Persist the cache atomically: write `<cache path>.tmp.<pid>` next to the
--- target, then rename it over the target, so an interrupted write leaves either
--- the old file or the new one — never a truncated one. Best effort: returns
--- false (and keeps the handle dirty for the next attempt) instead of throwing
--- when the cache directory is not writable.
---@return boolean saved
function Cache:save()
    if not self._dirty then
        return true
    end
    local path = M.cache_path(self.dir)
    local payload = { version = VERSION, dir = self.dir, entries = self._entries }
    local children = children_section(self)
    if children then
        payload.children = children
    end
    local ok_encode, encoded = pcall(vim.json.encode, payload)
    if not ok_encode or type(encoded) ~= "string" then
        return false
    end
    local ok_dir = pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":h"), "p")
    if not ok_dir then
        return false
    end
    local tmp = path .. ".tmp." .. tostring(vim.uv.getpid())
    local file = io.open(tmp, "w")
    if not file then
        return false
    end
    local wrote = file:write(encoded)
    file:close()
    local renamed = false
    if wrote then
        local ok_rename, result = pcall(vim.uv.fs_rename, tmp, path)
        renamed = ok_rename and result ~= nil
    end
    if not renamed then
        os.remove(tmp)
        return false
    end
    self._dirty = false
    return true
end

-- ---------------------------------------------------------------------------
-- Module API
-- ---------------------------------------------------------------------------

--- Test hook: override the cache base directory (`nil` restores the default).
--- Loaded handles are dropped, since they belong to the previous base directory.
---@param dir string? nil restores the default
---@return string? previous override
function M._set_base_dir(dir)
    local previous = base_dir_override
    if type(dir) ~= "string" or dir == "" then
        dir = nil
    end
    if dir ~= base_dir_override then
        handles = {}
    end
    base_dir_override = dir
    return previous
end

--- Test hook: drop every loaded handle. The base-directory override is a
--- separate hook (`_set_base_dir`), so a spec that changes it must do both.
function M._reset()
    handles = {}
end

--- Cache base directory: the plugin cache convention, `stdpath("cache")/pi/...`
--- (`~/.cache/nvim/pi/session-history` on a default Linux setup), so clearing the
--- editor cache clears this one too.
---@return string
function M.base_dir()
    return base_dir_override or (vim.fn.stdpath("cache") .. "/pi/session-history")
end

--- Cache file of one sessions directory.
---@param sessions_dir string
---@return string
function M.cache_path(sessions_dir)
    return M.base_dir() .. "/" .. path_hash(sessions_dir) .. ".json"
end

--- `fs_stat` of a session file: one syscall, no content read. nil when the file
--- is missing or the path is unusable.
---@param path string
---@return pi.StatResult?
function M.stat(path)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    local ok, stat = pcall(vim.uv.fs_stat, path)
    if not ok or type(stat) ~= "table" then
        return nil
    end
    return stat
end

--- Load (once, memoized) the cache handle of a sessions directory.
---@param sessions_dir string
---@return pi.SessionHistoryCache
function M.load(sessions_dir)
    local handle = handles[sessions_dir]
    if handle then
        return handle
    end
    ---@type pi.SessionHistoryCache
    local created = setmetatable({ dir = sessions_dir, _entries = {}, _dirty = false }, Cache)
    load_from_disk(created)
    handles[sessions_dir] = created
    return created
end

return M
