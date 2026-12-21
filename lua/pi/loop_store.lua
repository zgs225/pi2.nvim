--- Per-session JSON persistence for timed loops (`pi.loop`).
---
--- Pure Lua + libuv/vim: nothing is read, written, required or scheduled at
--- module load. `pi.config` and `pi.notify` are required lazily inside the
--- functions that need them, and config values are read at call time so a live
--- `setup()` change takes effect immediately.
---
--- One JSON file per session lives in `base_dir()`, named `<key>.json`. Reads
--- are bounded (`MAX_FILE_BYTES`), writes are atomic (a sibling temp file named
--- with the pid, fsync, then rename), and malformed or unsupported files are
--- quarantined by renaming them to `<key>.json.corrupt` rather than deleted.
--- The deferred orphan sweep enumerates the directory in bounded `fs_readdir`
--- batches and removes only stale `<hex>.json` files.

local M = {}

local uv = vim.uv or vim.loop

M.VERSION = 1
M.MAX_FILE_BYTES = 8 * 1024 * 1024
M.MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000

local DEFAULT_SWEEP_BATCH = 128
local SWEEP_READDIR_CHUNK = 128
local SWEEP_INTERVAL_MS = 250
local MAX_TEMP_ATTEMPTS = 100

---@class pi.LoopStoreKeys
---@field file? string
---@field fallback? string

---@class pi.LoopStoreSweepResult
---@field scanned integer
---@field removed integer
---@field done boolean

---@type string?
local base_dir_override = nil

---@type table<string, boolean>
local warned = {}

local sweep_generation = 0
local sweep_scheduled = false

---@type { dir?: any, dir_path?: string?, buf: table[], index: integer, eof: boolean }
local sweep = { buf = {}, index = 1, eof = false }

-- ---------------------------------------------------------------------------
-- Small pure helpers
-- ---------------------------------------------------------------------------

---@param s string
---@return string
local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@return string?
local function home_dir()
    local env_home = vim.env and vim.env.HOME
    if type(env_home) == "string" and env_home ~= "" then
        return env_home
    end
    if type(uv.os_homedir) == "function" then
        local ok, home = pcall(uv.os_homedir)
        if ok and type(home) == "string" and home ~= "" then
            return home
        end
    end
    return nil
end

---@param path string
---@return string?
local function expand_tilde(path)
    if path == "~" then
        return home_dir()
    end
    if path:sub(1, 2) == "~/" then
        local home = home_dir()
        if not home then
            return nil
        end
        return home .. path:sub(2)
    end
    return path
end

---@return string?
local function current_cwd()
    if type(uv.cwd) == "function" then
        local ok, cwd = pcall(uv.cwd)
        if ok and type(cwd) == "string" and cwd ~= "" then
            return cwd
        end
    end
    local ok, cwd = pcall(vim.fn.getcwd)
    if ok and type(cwd) == "string" and cwd ~= "" then
        return cwd
    end
    return nil
end

---@param path string
---@return string
local function lexical_normalize(path)
    local parts = {}
    for segment in path:gmatch("[^/]+") do
        if segment == ".." then
            if #parts > 0 then
                parts[#parts] = nil
            end
        elseif segment ~= "." then
            parts[#parts + 1] = segment
        end
    end
    if #parts == 0 then
        return "/"
    end
    return "/" .. table.concat(parts, "/")
end

---@param path string?
---@return string?
local function normalize_path_impl(path)
    if type(path) ~= "string" then
        return nil
    end
    local trimmed = trim(path)
    if trimmed == "" then
        return nil
    end
    local expanded = expand_tilde(trimmed)
    if not expanded or expanded == "" then
        return nil
    end
    if expanded:sub(1, 1) ~= "/" then
        local cwd = current_cwd()
        if not cwd then
            return nil
        end
        expanded = cwd .. "/" .. expanded
    end
    local normalized = nil
    if type(vim.fs) == "table" and type(vim.fs.normalize) == "function" then
        local ok, result = pcall(vim.fs.normalize, expanded, { expand_env = false })
        if ok and type(result) == "string" and result ~= "" then
            normalized = result
        else
            local ok_plain, plain = pcall(vim.fs.normalize, expanded)
            if ok_plain and type(plain) == "string" and plain ~= "" then
                normalized = plain
            end
        end
    end
    if not normalized then
        normalized = lexical_normalize(expanded)
    end
    if normalized:sub(1, 1) ~= "/" then
        normalized = "/" .. normalized
    end
    if #normalized > 1 then
        normalized = normalized:gsub("/+$", "")
        if normalized == "" then
            normalized = "/"
        end
    end
    return normalized
end

---@param dir string?
---@return string?
local function normalize_dir(dir)
    local normalized = normalize_path_impl(dir)
    if type(normalized) ~= "string" or normalized == "" then
        return nil
    end
    if #normalized > 1 then
        normalized = normalized:gsub("/+$", "")
    end
    return normalized
end

---@param dir string
---@param name string
---@return string
local function join_path(dir, name)
    if dir:sub(-1) == "/" then
        return dir .. name
    end
    return dir .. "/" .. name
end

---@param err_name any
---@param err_msg any
---@return boolean
local function is_enoent(err_name, err_msg)
    if err_name == "ENOENT" then
        return true
    end
    if type(err_msg) == "string" and err_msg:find("ENOENT", 1, true) then
        return true
    end
    return false
end

---@param key any
---@return boolean
local function valid_key(key)
    return type(key) == "string" and key ~= "" and key:match("^[0-9a-f]+$") ~= nil
end

---@param input string
---@return string?
local function sha_key(input)
    local ok, digest = pcall(vim.fn.sha256, input)
    if not ok or type(digest) ~= "string" or #digest < 16 then
        return nil
    end
    return digest:sub(1, 16)
end

-- ---------------------------------------------------------------------------
-- Lazy config / notify access
-- ---------------------------------------------------------------------------

---@return table
local function loop_config()
    local ok, Config = pcall(require, "pi.config")
    if ok and type(Config) == "table" and type(Config.options) == "table" then
        local cfg = Config.options.loop
        if type(cfg) == "table" then
            return cfg
        end
    end
    return {}
end

---@param key string
---@param message string
local function warn_once(key, message)
    if type(key) == "string" then
        if warned[key] then
            return
        end
        warned[key] = true
    end
    local ok, Notify = pcall(require, "pi.notify")
    if ok and type(Notify) == "table" and type(Notify.warn) == "function" then
        pcall(Notify.warn, message)
        return
    end
    pcall(vim.notify, message, vim.log.levels.WARN)
end

-- ---------------------------------------------------------------------------
-- Public config / path / key API
-- ---------------------------------------------------------------------------

--- Whether loop persistence is enabled. Explicit `false` disables it; an absent
--- or any other value keeps the default (enabled).
---@return boolean
function M.enabled()
    local ok, result = pcall(function()
        return loop_config().persist ~= false
    end)
    if not ok then
        return true
    end
    return result == true
end

--- Test hook: override the base directory (`nil` restores the configured default).
---@param dir string?
function M._set_base_dir(dir)
    if type(dir) == "string" and trim(dir) ~= "" then
        base_dir_override = dir
    else
        base_dir_override = nil
    end
end

--- Directory holding per-session loop files.
---@return string
function M.base_dir()
    local ok, result = pcall(function()
        if type(base_dir_override) == "string" then
            local override = normalize_dir(base_dir_override)
            if override then
                return override
            end
        end
        local configured = loop_config().persist_dir
        if type(configured) == "string" then
            local dir = normalize_dir(configured)
            if dir then
                return dir
            end
        end
        local ok_data, data = pcall(vim.fn.stdpath, "data")
        if not ok_data or type(data) ~= "string" or data == "" then
            local home = home_dir()
            data = (home or ".") .. "/.local/share"
        end
        if #data > 1 then
            data = data:gsub("/+$", "")
        end
        if data == "/" then
            return "/pi/loops"
        end
        return data .. "/pi/loops"
    end)
    if ok and type(result) == "string" and result ~= "" then
        return result
    end
    return "/pi/loops"
end

--- Normalize a path lexically (no filesystem I/O): make it absolute, expand a
--- leading `~`, collapse `.`/`..` and repeated/trailing slashes.
---@param path string?
---@return string?
function M.normalize_path(path)
    local ok, result = pcall(normalize_path_impl, path)
    if ok and type(result) == "string" then
        return result
    end
    return nil
end

--- Stable key for a session transcript path: sha256 of the normalized path,
--- truncated to 16 lowercase hex characters.
---@param session_file string?
---@return string?
function M.file_key(session_file)
    local ok, key = pcall(function()
        local normalized = normalize_path_impl(session_file)
        if not normalized then
            return nil
        end
        return sha_key(normalized)
    end)
    if ok and type(key) == "string" then
        return key
    end
    return nil
end

--- Fallback key for a stable session id + cwd. Temporary (`tmp-…`) ids and
--- empty inputs never get a key.
---@param session_id string?
---@param cwd string?
---@return string?
function M.fallback_key(session_id, cwd)
    local ok, key = pcall(function()
        if type(session_id) ~= "string" then
            return nil
        end
        local id = trim(session_id)
        if id == "" or id:sub(1, 4) == "tmp-" then
            return nil
        end
        local normalized_cwd = normalize_path_impl(cwd)
        if not normalized_cwd then
            return nil
        end
        return sha_key(id .. "\0" .. normalized_cwd)
    end)
    if ok and type(key) == "string" then
        return key
    end
    return nil
end

--- Session association keys: `file` from `session_file`, `fallback` from
--- `session.id` + `session.cwd`. Reads only those three fields and performs no I/O.
---@param session table?
---@return pi.LoopStoreKeys
function M.keys_for_session(session)
    local ok, result = pcall(function()
        local keys = {}
        if type(session) ~= "table" then
            return keys
        end
        local file = M.file_key(session.session_file)
        if file then
            keys.file = file
        end
        local fallback = M.fallback_key(session.id, session.cwd)
        if fallback then
            keys.fallback = fallback
        end
        return keys
    end)
    if ok and type(result) == "table" then
        return result
    end
    return {}
end

--- Preferred key for a session: file key first, then fallback key.
---@param session table?
---@return string?
function M.key_for_session(session)
    local ok, key = pcall(function()
        local keys = M.keys_for_session(session)
        return keys.file or keys.fallback
    end)
    if ok and type(key) == "string" then
        return key
    end
    return nil
end

--- Path of a key's JSON file under `base_dir()`.
---@param key string?
---@return string?
function M.path(key)
    local ok, result = pcall(function()
        if type(key) ~= "string" then
            return nil
        end
        local base = M.base_dir()
        if type(base) ~= "string" or base == "" then
            return nil
        end
        return join_path(base, key .. ".json")
    end)
    if ok and type(result) == "string" then
        return result
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Quarantine / read
-- ---------------------------------------------------------------------------

---@param fd any
local function safe_close(fd)
    if fd ~= nil then
        pcall(uv.fs_close, fd)
    end
end

---@param path string
---@return boolean ok
---@return string? err
local function quarantine_path(path)
    local ok, renamed, err, err_name = pcall(uv.fs_rename, path, path .. ".corrupt")
    if not ok then
        local msg = tostring(renamed)
        warn_once("quarantine:" .. path, "pi.loop_store: failed to quarantine " .. path .. ": " .. msg)
        return false, msg
    end
    if not renamed then
        if is_enoent(err_name, err) then
            return true, nil
        end
        local msg = tostring(err or err_name or "rename failed")
        warn_once("quarantine:" .. path, "pi.loop_store: failed to quarantine " .. path .. ": " .. msg)
        return false, msg
    end
    return true, nil
end

--- Rename `path(key)` to `<path>.corrupt`, preserving its contents. Safe on a
--- missing file and a no-op (zero I/O) when persistence is disabled.
---@param key string?
---@return boolean ok
---@return string? err
function M.quarantine(key)
    local ok, success, err = pcall(function()
        if not M.enabled() or not valid_key(key) then
            return true, nil
        end
        local path = M.path(key)
        if not path then
            return true, nil
        end
        return quarantine_path(path)
    end)
    if not ok then
        warn_once("quarantine-exception:" .. tostring(key), "pi.loop_store: quarantine failed: " .. tostring(success))
        return false, tostring(success)
    end
    return success == true, err
end

---@param path string
---@param kind string
---@param detail string
---@return nil
---@return string
local function reject_file(path, kind, detail)
    warn_once("read:" .. path .. ":" .. kind, "pi.loop_store: " .. detail .. " (" .. path .. ")")
    quarantine_path(path)
    return nil, kind
end

---@param decoded any
---@return "ok"|"corrupt"|"unsupported"
local function validate_record_shape(decoded)
    if type(decoded) ~= "table" then
        return "corrupt"
    end
    if type(decoded.version) ~= "number" then
        return "corrupt"
    end
    if decoded.version ~= M.VERSION then
        return "unsupported"
    end
    if type(decoded.loops) ~= "table" then
        return "corrupt"
    end
    for id, loop in pairs(decoded.loops) do
        if type(id) ~= "string" or type(loop) ~= "table" then
            return "corrupt"
        end
    end
    return "ok"
end

---@param key any
---@return table? record
---@return string? err_kind
local function read_impl(key)
    if not M.enabled() then
        return nil, "disabled"
    end
    if not valid_key(key) then
        return nil, nil
    end
    local path = M.path(key)
    if not path then
        return nil, nil
    end
    local ok_open, fd, open_err, open_name = pcall(uv.fs_open, path, "r", 438)
    if not ok_open then
        warn_once("read:" .. path .. ":io", "pi.loop_store: cannot open " .. path .. ": " .. tostring(fd))
        return nil, "io_error"
    end
    if not fd then
        if is_enoent(open_name, open_err) then
            return nil, "missing"
        end
        warn_once(
            "read:" .. path .. ":io",
            "pi.loop_store: cannot open " .. path .. ": " .. tostring(open_err or open_name)
        )
        return nil, "io_error"
    end
    local ok_stat, st, stat_err, stat_name = pcall(uv.fs_fstat, fd)
    if not ok_stat or type(st) ~= "table" then
        safe_close(fd)
        warn_once(
            "read:" .. path .. ":io",
            "pi.loop_store: cannot stat " .. path .. ": " .. tostring(st or stat_err or stat_name)
        )
        return nil, "io_error"
    end
    if st.type ~= "file" then
        safe_close(fd)
        return reject_file(path, "corrupt", "not a regular file")
    end
    local size = st.size
    if type(size) ~= "number" or size ~= size or size < 0 or size ~= math.floor(size) then
        safe_close(fd)
        return reject_file(path, "corrupt", "invalid file size")
    end
    if size > M.MAX_FILE_BYTES then
        safe_close(fd)
        return reject_file(path, "too_large", "file exceeds " .. tostring(M.MAX_FILE_BYTES) .. " bytes")
    end
    local chunks = {}
    local read_total = 0
    local read_failed = nil
    while read_total < size do
        local ok_read, data, read_err, read_name = pcall(uv.fs_read, fd, size - read_total, read_total)
        if not ok_read or type(data) ~= "string" then
            read_failed = tostring(data or read_err or read_name or "read failed")
            break
        end
        if #data == 0 then
            break
        end
        read_total = read_total + #data
        chunks[#chunks + 1] = data
    end
    safe_close(fd)
    if read_failed then
        warn_once("read:" .. path .. ":io", "pi.loop_store: cannot read " .. path .. ": " .. read_failed)
        return nil, "io_error"
    end
    local content = table.concat(chunks)
    local ok_decode, decoded = pcall(vim.json.decode, content)
    if not ok_decode or type(decoded) ~= "table" then
        return reject_file(path, "corrupt", "malformed JSON")
    end
    local shape = validate_record_shape(decoded)
    if shape == "unsupported" then
        return reject_file(path, "unsupported", "unsupported version " .. tostring(decoded.version))
    end
    if shape ~= "ok" then
        return reject_file(path, "corrupt", "invalid loop store record")
    end
    return decoded, nil
end

--- Read a session record. Returns `nil, "missing"` silently for a missing file;
--- `nil, "disabled"` (zero I/O) when persistence is disabled; `nil, "corrupt"`,
--- `nil, "unsupported"` or `nil, "too_large"` after warning once and quarantining
--- the bad file. Semantic validation of individual loops belongs to `pi.loop`.
---@param key string?
---@return table? record
---@return string? err_kind
function M.read(key)
    local ok, record, err_kind = pcall(read_impl, key)
    if ok then
        return record, err_kind
    end
    warn_once("read-exception:" .. tostring(key), "pi.loop_store: read failed: " .. tostring(record))
    return nil, "error"
end

-- ---------------------------------------------------------------------------
-- Write / delete
-- ---------------------------------------------------------------------------

---@param path string
---@return string?
local function parent_dir(path)
    local trimmed = path:gsub("/+$", "")
    if trimmed == "" then
        return nil
    end
    local parent = trimmed:match("^(.*)/[^/]+$")
    if parent == nil then
        return "."
    end
    if parent == "" then
        return "/"
    end
    return parent
end

--- Create every missing directory component of `dir` (mkdir -p).
---@param dir string
---@return boolean ok
---@return string? err
local function ensure_dir(dir)
    if type(dir) ~= "string" or dir == "" then
        return false, "invalid directory"
    end
    local missing = {}
    local cur = dir
    while cur and cur ~= "" do
        local ok, st, err, err_name = pcall(uv.fs_stat, cur)
        if not ok then
            return false, "stat " .. cur .. ": " .. tostring(st)
        end
        if st then
            if st.type ~= "directory" then
                return false, "not a directory: " .. cur
            end
            break
        end
        if not is_enoent(err_name, err) then
            return false, "stat " .. cur .. ": " .. tostring(err or err_name or "failed")
        end
        missing[#missing + 1] = cur
        local parent = parent_dir(cur)
        if not parent or parent == cur then
            break
        end
        cur = parent
    end
    for index = #missing, 1, -1 do
        local target = missing[index]
        local ok_mkdir, made, mkdir_err, mkdir_name = pcall(uv.fs_mkdir, target, 493)
        if not ok_mkdir or not made then
            local ok_stat, st = pcall(uv.fs_stat, target)
            if not (ok_stat and st and st.type == "directory") then
                return false,
                    "mkdir " .. target .. ": " .. tostring(not ok_mkdir and made or mkdir_err or mkdir_name or "failed")
            end
        end
    end
    return true, nil
end

---@return string
local function process_id()
    if type(uv.os_getpid) == "function" then
        local ok, pid = pcall(uv.os_getpid)
        if ok and type(pid) == "number" then
            return tostring(pid)
        end
    end
    local ok, pid = pcall(vim.fn.getpid)
    if ok and (type(pid) == "number" or type(pid) == "string") then
        return tostring(pid)
    end
    return "0"
end

---@param key any
---@param record table?
---@return boolean ok
---@return string? err
local function write_impl(key, record)
    if not M.enabled() then
        return true, nil
    end
    if not valid_key(key) then
        return true, nil
    end
    local path = M.path(key)
    if not path then
        return true, nil
    end
    if type(record) ~= "table" then
        warn_once("write:" .. path .. ":record", "pi.loop_store: refusing to write non-table record to " .. path)
        return false, "invalid record"
    end
    local base = M.base_dir()
    local ok_dir, dir_err = ensure_dir(base)
    if not ok_dir then
        warn_once(
            "write:" .. path .. ":mkdir",
            "pi.loop_store: cannot create " .. tostring(base) .. ": " .. tostring(dir_err)
        )
        return false, dir_err or "mkdir failed"
    end
    local ok_encode, encoded = pcall(vim.json.encode, record)
    if not ok_encode or type(encoded) ~= "string" then
        local encode_err = tostring(encoded)
        warn_once(
            "write:" .. path .. ":encode",
            "pi.loop_store: cannot encode record for " .. path .. ": " .. encode_err
        )
        return false, encode_err
    end
    local pid = process_id()
    local tmp = nil
    local fd = nil
    local open_error = nil
    for attempt = 0, MAX_TEMP_ATTEMPTS - 1 do
        local candidate = path .. ".tmp." .. pid
        if attempt > 0 then
            candidate = candidate .. "." .. tostring(attempt)
        end
        local ok_open, opened, open_err, open_name = pcall(uv.fs_open, candidate, "wx", 384)
        if not ok_open then
            open_error = tostring(opened)
            break
        end
        if opened then
            tmp = candidate
            fd = opened
            break
        end
        open_error = tostring(open_err or open_name or "open failed")
        if not (open_name == "EEXIST" or (type(open_err) == "string" and open_err:find("EEXIST", 1, true))) then
            break
        end
    end
    if not fd or not tmp then
        warn_once(
            "write:" .. path .. ":open",
            "pi.loop_store: cannot create temp file for " .. path .. ": " .. tostring(open_error)
        )
        return false, open_error or "open failed"
    end

    ---@param kind string
    ---@param message string
    ---@return boolean
    ---@return string
    local function fail(kind, message)
        if fd ~= nil then
            pcall(uv.fs_close, fd)
            fd = nil
        end
        if tmp ~= nil then
            pcall(uv.fs_unlink, tmp)
            tmp = nil
        end
        warn_once("write:" .. path .. ":" .. kind, "pi.loop_store: " .. message .. " (" .. path .. ")")
        return false, message
    end

    local offset = 0
    local length = #encoded
    while offset < length do
        local ok_write, written, write_err, write_name = pcall(uv.fs_write, fd, encoded, offset)
        if not ok_write or type(written) ~= "number" or written <= 0 then
            return fail(
                "write",
                "write failed: " .. tostring(not ok_write and written or write_err or write_name or "short write")
            )
        end
        offset = offset + written
    end
    local ok_sync, synced, sync_err, sync_name = pcall(uv.fs_fsync, fd)
    if not ok_sync or synced == nil or synced == false then
        return fail("fsync", "fsync failed: " .. tostring(not ok_sync and synced or sync_err or sync_name))
    end
    local ok_close, closed, close_err, close_name = pcall(uv.fs_close, fd)
    fd = nil
    if not ok_close or closed == nil or closed == false then
        if tmp ~= nil then
            pcall(uv.fs_unlink, tmp)
            tmp = nil
        end
        local message = "close failed: " .. tostring(not ok_close and closed or close_err or close_name)
        warn_once("write:" .. path .. ":close", "pi.loop_store: " .. message .. " (" .. path .. ")")
        return false, message
    end
    local ok_rename, renamed, rename_err, rename_name = pcall(uv.fs_rename, tmp, path)
    if not ok_rename or renamed ~= true then
        pcall(uv.fs_unlink, tmp)
        tmp = nil
        local message = "rename failed: " .. tostring(not ok_rename and renamed or rename_err or rename_name)
        warn_once("write:" .. path .. ":rename", "pi.loop_store: " .. message .. " (" .. path .. ")")
        return false, message
    end
    tmp = nil
    return true, nil
end

--- Write a session record atomically: encode JSON, write a sibling temp file
--- (`<path>.tmp.<pid>` with a numeric suffix on collision), fsync, close, rename.
--- No-op (zero I/O) when persistence is disabled or the key is invalid.
---@param key string?
---@param record table?
---@return boolean ok
---@return string? err
function M.write(key, record)
    local ok, success, err = pcall(write_impl, key, record)
    if ok then
        return success == true, err
    end
    warn_once("write-exception:" .. tostring(key), "pi.loop_store: write failed: " .. tostring(success))
    return false, tostring(success)
end

---@param key any
---@return boolean ok
---@return string? err
local function delete_impl(key)
    if not M.enabled() then
        return true, nil
    end
    if not valid_key(key) then
        return true, nil
    end
    local path = M.path(key)
    if not path then
        return true, nil
    end
    local ok, unlinked, err, err_name = pcall(uv.fs_unlink, path)
    if not ok then
        local message = tostring(unlinked)
        warn_once("delete:" .. path, "pi.loop_store: cannot delete " .. path .. ": " .. message)
        return false, message
    end
    if unlinked then
        return true, nil
    end
    if is_enoent(err_name, err) then
        return true, nil
    end
    local message = tostring(err or err_name or "unlink failed")
    warn_once("delete:" .. path, "pi.loop_store: cannot delete " .. path .. ": " .. message)
    return false, message
end

--- Delete a session record. Missing files succeed silently; a no-op (zero I/O)
--- when persistence is disabled or the key is invalid.
---@param key string?
---@return boolean ok
---@return string? err
function M.delete(key)
    local ok, success, err = pcall(delete_impl, key)
    if ok then
        return success == true, err
    end
    warn_once("delete-exception:" .. tostring(key), "pi.loop_store: delete failed: " .. tostring(success))
    return false, tostring(success)
end

-- ---------------------------------------------------------------------------
-- Monotonic <-> wall clock conversion (pure arithmetic, no system clock)
-- ---------------------------------------------------------------------------

---@param t number
---@param mono_ref number
---@param wall_ref number
---@return integer?
function M.mono_to_wall(t, mono_ref, wall_ref)
    local ok, result = pcall(function()
        if type(t) ~= "number" or type(mono_ref) ~= "number" or type(wall_ref) ~= "number" then
            return nil
        end
        if t ~= t or mono_ref ~= mono_ref or wall_ref ~= wall_ref then
            return nil
        end
        return math.floor(wall_ref + (t - mono_ref))
    end)
    if ok and type(result) == "number" then
        return result
    end
    return nil
end

---@param wall_t number
---@param mono_ref number
---@param wall_ref number
---@return integer?
function M.wall_to_mono(wall_t, mono_ref, wall_ref)
    local ok, result = pcall(function()
        if type(wall_t) ~= "number" or type(mono_ref) ~= "number" or type(wall_ref) ~= "number" then
            return nil
        end
        if wall_t ~= wall_t or mono_ref ~= mono_ref or wall_ref ~= wall_ref then
            return nil
        end
        return math.floor(mono_ref + (wall_t - wall_ref))
    end)
    if ok and type(result) == "number" then
        return result
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Deferred bounded orphan sweep
-- ---------------------------------------------------------------------------

---@param dir_path string
---@param kind string
---@param detail any
local function sweep_warn(dir_path, kind, detail)
    warn_once(
        "sweep:" .. tostring(dir_path) .. ":" .. kind,
        "pi.loop_store: orphan sweep " .. kind .. " failed: " .. tostring(detail)
    )
end

local function close_sweep_handle()
    local dir = sweep.dir
    sweep.dir = nil
    sweep.dir_path = nil
    sweep.buf = {}
    sweep.index = 1
    sweep.eof = false
    if dir then
        pcall(uv.fs_closedir, dir)
    end
end

---@param st table
---@return integer?
local function stat_mtime_ms(st)
    local mtime = st.mtime
    if type(mtime) == "table" then
        local sec = tonumber(mtime.sec)
        local nsec = tonumber(mtime.nsec) or 0
        if sec then
            return math.floor(sec * 1000 + nsec / 1000000)
        end
    elseif type(mtime) == "number" then
        return math.floor(mtime * 1000)
    end
    return nil
end

---@return integer?
local function wall_now_ms()
    if type(uv.gettimeofday) == "function" then
        local ok, sec, usec = pcall(uv.gettimeofday)
        if ok and type(sec) == "number" and type(usec) == "number" then
            return math.floor(sec * 1000 + usec / 1000)
        end
    end
    local ok, seconds = pcall(os.time)
    if ok and type(seconds) == "number" then
        return math.floor(seconds) * 1000
    end
    return nil
end

---@param batch_size? integer
---@return pi.LoopStoreSweepResult
local function sweep_impl(batch_size)
    local result = { scanned = 0, removed = 0, done = true }
    if not M.enabled() then
        close_sweep_handle()
        return result
    end
    if
        type(uv.fs_opendir) ~= "function"
        or type(uv.fs_readdir) ~= "function"
        or type(uv.fs_closedir) ~= "function"
        or type(uv.fs_stat) ~= "function"
        or type(uv.fs_unlink) ~= "function"
    then
        close_sweep_handle()
        return result
    end
    local limit = DEFAULT_SWEEP_BATCH
    if type(batch_size) == "number" and batch_size == batch_size and batch_size >= 1 then
        limit = math.floor(batch_size)
    end
    local dir_path = M.base_dir()
    if type(dir_path) ~= "string" or dir_path == "" then
        close_sweep_handle()
        return result
    end
    if sweep.dir and sweep.dir_path ~= dir_path then
        close_sweep_handle()
    end
    if not sweep.dir then
        local ok_open, handle, open_err, open_name = pcall(uv.fs_opendir, dir_path, nil, SWEEP_READDIR_CHUNK)
        if not ok_open then
            close_sweep_handle()
            sweep_warn(dir_path, "open", handle)
            return result
        end
        if not handle then
            close_sweep_handle()
            if not is_enoent(open_name, open_err) then
                sweep_warn(dir_path, "open", open_err or open_name)
            end
            return result
        end
        sweep.dir = handle
        sweep.dir_path = dir_path
        sweep.buf = {}
        sweep.index = 1
        sweep.eof = false
    end
    result.done = false
    local processed = 0
    while processed < limit do
        if sweep.index > #sweep.buf then
            if sweep.eof then
                close_sweep_handle()
                result.done = true
                return result
            end
            local ok_read, entries, read_err, read_name = pcall(uv.fs_readdir, sweep.dir, nil)
            if not ok_read then
                sweep_warn(dir_path, "readdir", entries)
                close_sweep_handle()
                result.done = true
                return result
            end
            if entries == nil then
                if read_err ~= nil or read_name ~= nil then
                    sweep_warn(dir_path, "readdir", read_err or read_name)
                end
                sweep.eof = true
                close_sweep_handle()
                result.done = true
                return result
            end
            if type(entries) ~= "table" or #entries == 0 then
                sweep.eof = true
                close_sweep_handle()
                result.done = true
                return result
            end
            sweep.buf = entries
            sweep.index = 1
        end
        local entry = sweep.buf[sweep.index]
        sweep.index = sweep.index + 1
        processed = processed + 1
        result.scanned = result.scanned + 1
        local name = nil
        if type(entry) == "table" then
            name = entry.name
        elseif type(entry) == "string" then
            name = entry
        end
        if type(name) == "string" and name:match("^[0-9a-f]+%.json$") then
            local full = join_path(dir_path, name)
            local ok_stat, st, stat_err, stat_name = pcall(uv.fs_stat, full)
            if not ok_stat then
                sweep_warn(dir_path, "stat", st)
            elseif st then
                if st.type == "file" then
                    local mtime_ms = stat_mtime_ms(st)
                    local now_ms = wall_now_ms()
                    if mtime_ms and now_ms and (now_ms - mtime_ms) > M.MAX_AGE_MS then
                        local ok_unlink, unlinked, unlink_err, unlink_name = pcall(uv.fs_unlink, full)
                        if ok_unlink and unlinked then
                            result.removed = result.removed + 1
                        elseif not is_enoent(unlink_name, unlink_err) then
                            sweep_warn(dir_path, "unlink", not ok_unlink and unlinked or unlink_err or unlink_name)
                        end
                    end
                end
            elseif not is_enoent(stat_name, stat_err) then
                sweep_warn(dir_path, "stat", stat_err or stat_name)
            end
        end
    end
    result.done = false
    return result
end

--- One bounded orphan-sweep batch over `base_dir()`. Only `<lowercase-hex>.json`
--- regular files whose mtime is older than `MAX_AGE_MS` are removed; the open
--- directory handle and any readdir remainder stay in module state between calls.
--- Each call examines at most `batch_size` directory entries (default 128).
--- No-op (zero I/O) when disabled; a missing base dir returns done with no warn.
---@param batch_size? integer
---@return pi.LoopStoreSweepResult
function M.sweep_once(batch_size)
    local ok, result = pcall(sweep_impl, batch_size)
    if ok and type(result) == "table" then
        return result
    end
    close_sweep_handle()
    sweep_warn("", "internal", result)
    return { scanned = 0, removed = 0, done = true }
end

---@param generation integer
local function schedule_tick(generation)
    if generation ~= sweep_generation then
        return
    end
    local ok, result = pcall(M.sweep_once)
    if generation ~= sweep_generation then
        return
    end
    if not ok or type(result) ~= "table" or result.done then
        sweep_scheduled = false
        return
    end
    local ok_defer = pcall(vim.defer_fn, function()
        schedule_tick(generation)
    end, SWEEP_INTERVAL_MS)
    if not ok_defer then
        sweep_scheduled = false
    end
end

--- Schedule the deferred orphan sweep: repeated bounded `sweep_once` ticks via
--- `vim.defer_fn` until done (or until `_reset` invalidates the generation).
--- Never called at module load.
function M.schedule_sweep()
    local ok = pcall(function()
        if not M.enabled() then
            return
        end
        if sweep_scheduled then
            return
        end
        sweep_scheduled = true
        local generation = sweep_generation
        local ok_defer = pcall(vim.defer_fn, function()
            schedule_tick(generation)
        end, SWEEP_INTERVAL_MS)
        if not ok_defer then
            sweep_scheduled = false
        end
    end)
    if not ok then
        sweep_scheduled = false
    end
end

-- ---------------------------------------------------------------------------
-- Test hook
-- ---------------------------------------------------------------------------

--- Reset test overrides, warn-once state and sweep state/generation without
--- touching any files on disk.
function M._reset()
    pcall(function()
        base_dir_override = nil
        warned = {}
        sweep_generation = sweep_generation + 1
        sweep_scheduled = false
        close_sweep_handle()
    end)
end

return M
