--- Append-only per-owner ledger for loop history, with folded reads and
--- compaction.
---
--- Lazy I/O: nothing is read, written, required or scheduled at module load.
--- Every public function returns false/nil on invalid input or I/O failure
--- instead of throwing. Files live under `base_dir()` as `<key>.jsonl` (key =
--- 16 hex characters passed by the caller). `read` folds the ledger, bounds
--- the file read to the last 4 MiB and caps rounds/events in the result.
--- `compact` atomically rewrites the folded ledger in canonical order; every
--- 64th successful append triggers it automatically.

local uv = vim.uv or vim.loop

local M = {}

M.VERSION = 1
M.MAX_ROUNDS = 200
M.MAX_EVENTS = 500

local MAX_READ_BYTES = 4 * 1024 * 1024
local AUTO_COMPACT_EVERY = 64
local MAX_TEMP_ATTEMPTS = 100

---@class pi.LoopHistoryRound
---@field loop_id string
---@field iteration integer
---@field status string
---@field title? string
---@field started_at? integer
---@field settled_at? integer
---@field duration_ms? integer
---@field round_session_id? string
---@field round_session_file? string
---@field headline? string
---@field excerpt? string
---@field error? string
---@field usage? table
---@field backfilled? boolean

---@class pi.LoopHistoryEvent
---@field id? string
---@field at number
---@field loop_id string
---@field kind string
---@field severity "info"|"ok"|"warn"|"error"
---@field message string
---@field iteration? integer
---@field session_id? string
---@field title? string

---@class pi.LoopHistoryMeta
---@field id string
---@field title? string
---@field prompt_source? string
---@field context? string
---@field created_at? integer
---@field closed_at? integer
---@field close_reason? string
---@field state? string

---@class pi.LoopHistoryTruncated
---@field bytes boolean True when the ledger file exceeded the read window (oldest lines skipped)
---@field rounds boolean True when the per-loop round cap dropped older rounds
---@field events boolean True when the global event cap dropped older events
---@field rounds_dropped integer
---@field events_dropped integer
---@field rounds_kept integer
---@field events_kept integer

---@class pi.LoopHistoryFolded
---@field loops table<string, pi.LoopHistoryMeta>
---@field rounds table<string, pi.LoopHistoryRound[]>
---@field events table<string, pi.LoopHistoryEvent[]>
---@field truncated pi.LoopHistoryTruncated Bounded-read honesty: what was dropped, never silent

---@type string?
local base_dir_override = nil

---@type table<string, integer>
local append_counts = {}

---@type table<string, boolean>
local compacting = {}

---@type table<string, boolean>
local auto_compacting = {}

local event_seq = 0

---@type table<string, boolean>
local VALID_STATUS = {
    completed = true,
    failed = true,
    aborted = true,
    interrupted = true,
}

--- Valid `status` values for a merged round record (settled plus running).
---@type table<string, boolean>
local VALID_ROUND_STATUS = {
    running = true,
    completed = true,
    failed = true,
    aborted = true,
    interrupted = true,
}

-- ---------------------------------------------------------------------------
-- Small pure helpers
-- ---------------------------------------------------------------------------

---@param text string
---@return string
local function trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param value any
---@return boolean
local function is_finite_number(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

---@param value any
---@return boolean
local function valid_key(value)
    return type(value) == "string" and #value == 16 and value:match("^[0-9a-fA-F]+$") ~= nil
end

---@param value any
---@return boolean
local function valid_loop_id(value)
    return type(value) == "string" and value ~= ""
end

---@param value any
---@return boolean
local function valid_iteration(value)
    return is_finite_number(value) and value > 0 and value == math.floor(value)
end

---@param err_name any
---@param err_msg any
---@return boolean
local function is_enoent(err_name, err_msg)
    if err_name == "ENOENT" then
        return true
    end
    return type(err_msg) == "string" and err_msg:find("ENOENT", 1, true) ~= nil
end

---@return integer
local function wall_now_ms()
    if type(uv) == "table" and type(uv.gettimeofday) == "function" then
        local ok, sec, usec = pcall(uv.gettimeofday)
        if ok and type(sec) == "number" and type(usec) == "number" then
            return math.floor(sec * 1000 + usec / 1000)
        end
    end
    local ok, seconds = pcall(os.time)
    if ok and type(seconds) == "number" then
        return math.floor(seconds) * 1000
    end
    return 0
end

---@param at number
---@return string
local function format_id_at(at)
    if is_finite_number(at) and at == math.floor(at) and math.abs(at) < 9e15 then
        return string.format("%.0f", at)
    end
    return tostring(at)
end

---@return string
local function process_id()
    if type(uv) == "table" and type(uv.os_getpid) == "function" then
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

---@param fd any
local function safe_close(fd)
    if fd ~= nil then
        pcall(uv.fs_close, fd)
    end
end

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
---@return boolean
local function ensure_dir(dir)
    if type(dir) ~= "string" or dir == "" then
        return false
    end
    ---@type string[]
    local missing = {}
    local cur = dir
    while cur and cur ~= "" do
        local ok, st, err, err_name = pcall(uv.fs_stat, cur)
        if not ok then
            return false
        end
        if st then
            if st.type ~= "directory" then
                return false
            end
            break
        end
        if not is_enoent(err_name, err) then
            return false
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
        local ok_mkdir, made = pcall(uv.fs_mkdir, target, 493)
        if not ok_mkdir or not made then
            local ok_stat, st = pcall(uv.fs_stat, target)
            if not (ok_stat and st and st.type == "directory") then
                return false
            end
        end
    end
    return true
end

---@param key string
---@return string
local function target_path(key)
    local base = M.base_dir()
    if base:sub(-1) == "/" then
        return base .. key .. ".jsonl"
    end
    return base .. "/" .. key .. ".jsonl"
end

---@param record table
---@return string?
local function encode_line(record)
    local ok, encoded = pcall(vim.json.encode, record)
    if ok and type(encoded) == "string" then
        return encoded
    end
    return nil
end

---@param target table
---@param source table
---@param fields string[]
local function copy_fields(target, source, fields)
    for _, field in ipairs(fields) do
        local value = source[field]
        if value ~= nil then
            target[field] = value
        end
    end
end

---@param fd any
---@param data string
---@param append boolean
---@return boolean
local function write_all(fd, data, append)
    local offset = 0
    local length = #data
    local guard = 0
    while offset < length and guard < 1000 do
        guard = guard + 1
        local chunk = data:sub(offset + 1)
        local write_offset = append and -1 or offset
        local ok, written = pcall(uv.fs_write, fd, chunk, write_offset)
        if not ok or type(written) ~= "number" or written <= 0 then
            return false
        end
        offset = offset + written
    end
    return offset >= length
end

-- ---------------------------------------------------------------------------
-- Public path / test hooks
-- ---------------------------------------------------------------------------

--- Test hook: override the base directory (`nil` restores the default).
---@param dir string?
function M._set_base_dir(dir)
    if type(dir) == "string" and trim(dir) ~= "" then
        base_dir_override = dir
    else
        base_dir_override = nil
    end
end

--- Clear internal append counters, recursion guards and the event sequence.
function M._reset()
    append_counts = {}
    compacting = {}
    auto_compacting = {}
    event_seq = 0
end

--- Directory holding per-owner loop history ledgers.
---@return string
function M.base_dir()
    if type(base_dir_override) == "string" and base_dir_override ~= "" then
        return base_dir_override
    end
    local ok, data = pcall(function()
        if type(vim) == "table" and type(vim.fn) == "table" and type(vim.fn.stdpath) == "function" then
            return vim.fn.stdpath("data")
        end
        return nil
    end)
    if ok and type(data) == "string" and data ~= "" then
        return data .. "/pi/loops_history"
    end
    local home = nil
    if type(vim) == "table" and type(vim.env) == "table" then
        local env_home = vim.env.HOME
        if type(env_home) == "string" and env_home ~= "" then
            home = env_home
        end
    end
    if not home and type(uv) == "table" and type(uv.os_homedir) == "function" then
        local ok_home, homedir = pcall(uv.os_homedir)
        if ok_home and type(homedir) == "string" and homedir ~= "" then
            home = homedir
        end
    end
    if home then
        return home .. "/.local/share/nvim/pi/loops_history"
    end
    return "/tmp/pi/loops_history"
end

--- Resolve the history key for a session through `pi.loop_store` (lazy
--- require). Returns nil when the store is unavailable or errors.
---@param session table?
---@return string?
function M.key_for_session(session)
    local ok_call, key = pcall(function()
        local Store = require("pi.loop_store")
        if type(Store) ~= "table" or type(Store.key_for_session) ~= "function" then
            return nil
        end
        return Store.key_for_session(session)
    end)
    if ok_call and type(key) == "string" and key ~= "" then
        return key
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Append path + auto compaction
-- ---------------------------------------------------------------------------

---@param key string
---@param line table
---@return boolean
local function write_append(key, line)
    local encoded = encode_line(line)
    if not encoded then
        return false
    end
    local path = target_path(key)
    local dir = parent_dir(path)
    if dir and not ensure_dir(dir) then
        return false
    end
    local ok_open, fd = pcall(uv.fs_open, path, "a", 420)
    if not ok_open or not fd then
        return false
    end
    local ok_write = write_all(fd, encoded .. "\n", true)
    if ok_write then
        pcall(uv.fs_fsync, fd)
    end
    safe_close(fd)
    return ok_write
end

---@param key string
---@param line table
---@return boolean
local function append_record(key, line)
    local ok_call, written = pcall(write_append, key, line)
    if not ok_call or written ~= true then
        return false
    end
    local count = (append_counts[key] or 0) + 1
    append_counts[key] = count
    if count >= AUTO_COMPACT_EVERY and not compacting[key] and not auto_compacting[key] then
        append_counts[key] = 0
        auto_compacting[key] = true
        pcall(M.compact, key)
        auto_compacting[key] = nil
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Read / fold
-- ---------------------------------------------------------------------------

---@return pi.LoopHistoryTruncated
local function empty_truncated()
    return {
        bytes = false,
        rounds = false,
        events = false,
        rounds_dropped = 0,
        events_dropped = 0,
        rounds_kept = 0,
        events_kept = 0,
    }
end

---@return pi.LoopHistoryFolded
local function empty_result()
    return { loops = {}, rounds = {}, events = {}, truncated = empty_truncated() }
end

---@param line any
---@return number
local function event_at_value(line)
    if type(line) == "table" and is_finite_number(line.at) then
        return line.at
    end
    return 0
end

--- Fields a `round_started` line may carry; a settled or merged `round` line
--- copies every non-reserved field instead, so a new field never needs a
--- second list to survive the fold.
---@type string[]
local ROUND_START_FIELDS = {
    "title",
    "round_session_id",
    "round_session_file",
    "session_id",
    "session_file",
    "workspace",
    "model",
    "thinking_level",
    "started_at",
}

---@param path string
---@return string? content
---@return "ok"|"missing"|"error" status
---@return boolean bytes_truncated
local function load_content(path)
    local ok_open, fd, open_err, open_name = pcall(uv.fs_open, path, "r", 438)
    if not ok_open then
        return nil, "error", false
    end
    if not fd then
        if is_enoent(open_name, open_err) then
            return nil, "missing", false
        end
        return nil, "error", false
    end
    local ok_stat, st = pcall(uv.fs_fstat, fd)
    if not ok_stat or type(st) ~= "table" then
        safe_close(fd)
        return nil, "error", false
    end
    if st.type ~= nil and st.type ~= "file" then
        safe_close(fd)
        return nil, "error", false
    end
    local size = st.size
    if not is_finite_number(size) or size < 0 then
        safe_close(fd)
        return nil, "error", false
    end
    if size == 0 then
        safe_close(fd)
        return "", "ok", false
    end
    local offset = 0
    local to_read = size
    local truncated = false
    if size > MAX_READ_BYTES then
        offset = size - MAX_READ_BYTES
        to_read = MAX_READ_BYTES
        truncated = true
    end
    ---@type string[]
    local chunks = {}
    local total = 0
    local read_failed = false
    while total < to_read do
        local ok_read, data = pcall(uv.fs_read, fd, to_read - total, offset + total)
        if not ok_read or type(data) ~= "string" then
            read_failed = true
            break
        end
        if #data == 0 then
            break
        end
        chunks[#chunks + 1] = data
        total = total + #data
    end
    safe_close(fd)
    if read_failed then
        return nil, "error", false
    end
    local content = table.concat(chunks)
    if truncated then
        local newline = content:find("\n", 1, true)
        if newline then
            content = content:sub(newline + 1)
        else
            content = ""
        end
    end
    return content, "ok", truncated
end

---@param round pi.LoopHistoryRound
local function normalize_round_aliases(round)
    if type(round.round_session_id) ~= "string" and type(round.session_id) == "string" then
        round.round_session_id = round.session_id
    end
    if type(round.session_id) ~= "string" and type(round.round_session_id) == "string" then
        round.session_id = round.round_session_id
    end
    if type(round.round_session_file) ~= "string" and type(round.session_file) == "string" then
        round.round_session_file = round.session_file
    end
    if type(round.session_file) ~= "string" and type(round.round_session_file) == "string" then
        round.session_file = round.round_session_file
    end
end

---@param content string
---@param bytes_truncated? boolean
---@return pi.LoopHistoryFolded
local function fold_content(content, bytes_truncated)
    local result = empty_result()
    local trunc = result.truncated
    trunc.bytes = bytes_truncated == true
    ---@type table<string, table<number, pi.LoopHistoryRound>>
    local round_maps = {}
    ---@type table<any, boolean>
    local seen_event_ids = {}
    ---@type { event: pi.LoopHistoryEvent, order: integer }[]
    local flat_events = {}

    for raw_line in (content .. "\n"):gmatch("(.-)\n") do
        local line = trim(raw_line)
        if line ~= "" then
            local ok_decode, decoded = pcall(vim.json.decode, line)
            if ok_decode and type(decoded) == "table" then
                local line_type = decoded.type
                if line_type == "loop_meta" then
                    local loop_id = decoded.loop_id
                    if not valid_loop_id(loop_id) then
                        loop_id = decoded.id
                    end
                    if valid_loop_id(loop_id) then
                        local meta = result.loops[loop_id]
                        if not meta then
                            meta = { id = loop_id }
                            result.loops[loop_id] = meta
                        end
                        for field, value in pairs(decoded) do
                            if field ~= "type" and field ~= "v" and field ~= "loop_id" and field ~= "id" then
                                if value ~= nil then
                                    meta[field] = value
                                end
                            end
                        end
                        meta.id = loop_id
                    end
                elseif line_type == "round_started" or line_type == "round_settled" or line_type == "round" then
                    local loop_id = decoded.loop_id
                    local iteration = decoded.iteration
                    if valid_loop_id(loop_id) and valid_iteration(iteration) then
                        local by_iter = round_maps[loop_id]
                        if not by_iter then
                            by_iter = {}
                            round_maps[loop_id] = by_iter
                        end
                        local round = by_iter[iteration]
                        local is_new = false
                        if not round then
                            round = { loop_id = loop_id, iteration = iteration, status = "running" }
                            by_iter[iteration] = round
                            is_new = true
                        end
                        if line_type == "round_started" then
                            copy_fields(round, decoded, ROUND_START_FIELDS)
                            if is_new and type(decoded.status) == "string" and decoded.status ~= "" then
                                round.status = decoded.status
                            end
                        else
                            for field, value in pairs(decoded) do
                                if
                                    field ~= "type"
                                    and field ~= "v"
                                    and field ~= "loop_id"
                                    and field ~= "iteration"
                                    and value ~= nil
                                then
                                    round[field] = value
                                end
                            end
                            if is_new and (type(round.status) ~= "string" or round.status == "") then
                                round.status = "running"
                            end
                        end
                    end
                elseif line_type == "loop_closed" then
                    local loop_id = decoded.loop_id
                    if valid_loop_id(loop_id) then
                        local meta = result.loops[loop_id]
                        if not meta then
                            meta = { id = loop_id }
                            result.loops[loop_id] = meta
                        end
                        if decoded.closed_at ~= nil then
                            meta.closed_at = decoded.closed_at
                        end
                        if decoded.close_reason ~= nil then
                            meta.close_reason = decoded.close_reason
                        end
                        if decoded.state ~= nil then
                            meta.state = decoded.state
                        end
                        if decoded.title ~= nil then
                            meta.title = decoded.title
                        end
                    end
                elseif line_type == "event" then
                    local loop_id = decoded.loop_id
                    if valid_loop_id(loop_id) then
                        local id = decoded.id
                        local duplicate = false
                        if id ~= nil then
                            if seen_event_ids[id] then
                                duplicate = true
                            else
                                seen_event_ids[id] = true
                            end
                        end
                        if not duplicate then
                            local event = {}
                            for field, value in pairs(decoded) do
                                if field ~= "type" and field ~= "v" and value ~= nil then
                                    event[field] = value
                                end
                            end
                            event.loop_id = loop_id
                            flat_events[#flat_events + 1] = { event = event, order = #flat_events + 1 }
                        end
                    end
                end
            end
        end
    end

    for loop_id, by_iter in pairs(round_maps) do
        ---@type pi.LoopHistoryRound[]
        local list = {}
        for _, round in pairs(by_iter) do
            normalize_round_aliases(round)
            list[#list + 1] = round
        end
        table.sort(list, function(a, b)
            local a_iter = is_finite_number(a.iteration) and a.iteration or 0
            local b_iter = is_finite_number(b.iteration) and b.iteration or 0
            if a_iter ~= b_iter then
                return a_iter > b_iter
            end
            return tostring(a.loop_id) < tostring(b.loop_id)
        end)
        if #list > M.MAX_ROUNDS then
            trunc.rounds_dropped = trunc.rounds_dropped + (#list - M.MAX_ROUNDS)
            ---@type pi.LoopHistoryRound[]
            local trimmed = {}
            for i = 1, M.MAX_ROUNDS do
                trimmed[i] = list[i]
            end
            list = trimmed
        end
        trunc.rounds_kept = trunc.rounds_kept + #list
        if #list > 0 then
            result.rounds[loop_id] = list
        end
    end

    table.sort(flat_events, function(a, b)
        local a_at = event_at_value(a.event)
        local b_at = event_at_value(b.event)
        if a_at ~= b_at then
            return a_at < b_at
        end
        return a.order < b.order
    end)
    local first_event = 1
    if #flat_events > M.MAX_EVENTS then
        trunc.events_dropped = #flat_events - M.MAX_EVENTS
        first_event = #flat_events - M.MAX_EVENTS + 1
    end
    for i = first_event, #flat_events do
        local event = flat_events[i].event
        local loop_id = event.loop_id
        local bucket = result.events[loop_id]
        if not bucket then
            bucket = {}
            result.events[loop_id] = bucket
        end
        bucket[#bucket + 1] = event
    end
    trunc.events_kept = #flat_events - trunc.events_dropped
    if trunc.rounds_dropped > 0 then
        trunc.rounds = true
    end
    if trunc.events_dropped > 0 then
        trunc.events = true
    end
    return result
end

---@param key string
---@return pi.LoopHistoryFolded? result
---@return "ok"|"missing"|"error" status
local function load_folded(key)
    local ok_content, content, status, bytes_truncated = pcall(load_content, target_path(key))
    if not ok_content then
        return nil, "error"
    end
    if status ~= "ok" or type(content) ~= "string" then
        return empty_result(), status or "error"
    end
    local ok_fold, result = pcall(fold_content, content, bytes_truncated)
    if not ok_fold or type(result) ~= "table" then
        return nil, "error"
    end
    return result, "ok"
end

--- Read and fold the ledger for `key`. A missing file or unreadable file
--- returns an empty structure (never throws); an invalid key returns nil.
---@param key any
---@return pi.LoopHistoryFolded?
function M.read(key)
    if not valid_key(key) then
        return nil
    end
    local ok_call, result = pcall(load_folded, key)
    if ok_call and type(result) == "table" then
        return result
    end
    return empty_result()
end

-- ---------------------------------------------------------------------------
-- Writers
-- ---------------------------------------------------------------------------

---@param key any
---@param meta any
---@return boolean
function M.record_loop_meta(key, meta)
    if not valid_key(key) or type(meta) ~= "table" then
        return false
    end
    local loop_id = meta.id
    if not valid_loop_id(loop_id) then
        loop_id = meta.loop_id
    end
    if not valid_loop_id(loop_id) then
        return false
    end
    local line = { type = "loop_meta", v = M.VERSION, loop_id = loop_id, id = loop_id }
    for field, value in pairs(meta) do
        if field ~= "type" and field ~= "v" and field ~= "loop_id" and value ~= nil then
            line[field] = value
        end
    end
    line.id = loop_id
    return append_record(key, line)
end

--- Shared writer for one round ledger line. `line_type` is `"round"` (one
--- merged record per recorded state), `"round_started"` or `"round_settled"`
--- (the v1 split shape). Every non-reserved field of `round` is copied, so a
--- new round field needs no change here.
---@param key string
---@param round table
---@param line_type "round"|"round_started"|"round_settled"
---@param with_status boolean
---@return boolean
local function write_round_line(key, round, line_type, with_status)
    local loop_id = round.loop_id
    local iteration = round.iteration
    if not valid_loop_id(loop_id) or not valid_iteration(iteration) then
        return false
    end
    local status = round.status
    if status == nil or status == "" then
        status = "running"
    end
    if with_status and not VALID_ROUND_STATUS[status] then
        return false
    end
    local line = { type = line_type, v = M.VERSION, loop_id = loop_id, iteration = iteration }
    if with_status then
        line.status = status
    end
    for field, value in pairs(round) do
        if
            field ~= "type"
            and field ~= "v"
            and field ~= "loop_id"
            and field ~= "iteration"
            and field ~= "status"
            and value ~= nil
        then
            line[field] = value
        end
    end
    if line_type ~= "round_settled" and not is_finite_number(line.started_at) then
        line.started_at = wall_now_ms()
    end
    if line_type == "round_settled" or (with_status and status ~= "running") then
        if not is_finite_number(line.settled_at) then
            line.settled_at = wall_now_ms()
        end
    end
    return append_record(key, line)
end

--- Record one merged round line (`type = "round"`): the started facts and the
--- settled outcome of ONE iteration as a single self-contained record. A later
--- line for the same iteration merges by iteration on read, so the start can be
--- recorded first and the outcome appended when the round settles.
---
--- Carries `session_id`/`session_file`, `started_at`/`settled_at`, `duration_ms`,
--- `status`, `headline`, `excerpt`, `error`, `workspace`, `model`,
--- `thinking_level` and `usage` when the caller provides them.
---@param key any
---@param round any
---@return boolean
function M.record_round(key, round)
    if not valid_key(key) or type(round) ~= "table" then
        return false
    end
    return write_round_line(key, round, "round", true)
end

---@param key any
---@param round any
---@return boolean
function M.record_round_started(key, round)
    if not valid_key(key) or type(round) ~= "table" then
        return false
    end
    return write_round_line(key, round, "round_started", false)
end

---@param key any
---@param round any
---@return boolean
function M.record_round_settled(key, round)
    if not valid_key(key) or type(round) ~= "table" then
        return false
    end
    if not VALID_STATUS[round.status] then
        return false
    end
    return write_round_line(key, round, "round_settled", true)
end

---@param key any
---@param event any
---@return boolean
function M.record_event(key, event)
    if not valid_key(key) or type(event) ~= "table" then
        return false
    end
    local loop_id = event.loop_id
    local kind = event.kind
    if not valid_loop_id(loop_id) or type(kind) ~= "string" or kind == "" then
        return false
    end
    local at = event.at
    if not is_finite_number(at) then
        at = wall_now_ms()
    end
    local severity = event.severity
    if type(severity) ~= "string" or severity == "" then
        severity = "info"
    end
    local message
    if event.message == nil then
        message = ""
    else
        message = tostring(event.message)
    end
    local id = event.id
    if type(id) ~= "string" or id == "" then
        if id ~= nil and id ~= "" then
            id = tostring(id)
        else
            event_seq = event_seq + 1
            id = loop_id .. ":" .. kind .. ":" .. format_id_at(at) .. ":" .. tostring(event_seq)
        end
    end
    local line = {
        type = "event",
        v = M.VERSION,
        id = id,
        at = at,
        loop_id = loop_id,
        kind = kind,
        severity = severity,
        message = message,
    }
    copy_fields(line, event, { "iteration", "session_id", "title" })
    return append_record(key, line)
end

---@param key any
---@param info any
---@return boolean
function M.record_loop_closed(key, info)
    if not valid_key(key) or type(info) ~= "table" then
        return false
    end
    local loop_id = info.loop_id
    if not valid_loop_id(loop_id) then
        loop_id = info.id
    end
    if not valid_loop_id(loop_id) then
        return false
    end
    local closed_at = info.closed_at
    if not is_finite_number(closed_at) then
        closed_at = wall_now_ms()
    end
    local line = {
        type = "loop_closed",
        v = M.VERSION,
        loop_id = loop_id,
        closed_at = closed_at,
    }
    copy_fields(line, info, { "close_reason", "state", "title" })
    return append_record(key, line)
end

---@param key any
---@param round any
---@return boolean
function M.record_backfilled_round(key, round)
    if not valid_key(key) or type(round) ~= "table" then
        return false
    end
    local loop_id = round.loop_id
    local iteration = round.iteration
    if not valid_loop_id(loop_id) or not valid_iteration(iteration) then
        return false
    end
    local status = round.status
    if not VALID_STATUS[status] then
        status = "completed"
    end
    local now = nil
    local started_at = round.started_at
    if not is_finite_number(started_at) then
        if is_finite_number(round.settled_at) then
            started_at = round.settled_at
        else
            now = wall_now_ms()
            started_at = now
        end
    end
    local settled_at = round.settled_at
    if not is_finite_number(settled_at) then
        if is_finite_number(round.started_at) then
            settled_at = round.started_at
        else
            now = now or wall_now_ms()
            settled_at = now
        end
    end
    local started_line = {
        type = "round_started",
        v = M.VERSION,
        loop_id = loop_id,
        iteration = iteration,
        started_at = started_at,
    }
    copy_fields(started_line, round, {
        "title",
        "round_session_id",
        "round_session_file",
        "session_id",
        "session_file",
        "workspace",
        "model",
        "thinking_level",
    })
    local settled_line = {
        type = "round_settled",
        v = M.VERSION,
        loop_id = loop_id,
        iteration = iteration,
        status = status,
        started_at = started_at,
        settled_at = settled_at,
        backfilled = true,
    }
    copy_fields(settled_line, round, {
        "title",
        "round_session_id",
        "round_session_file",
        "session_id",
        "session_file",
        "workspace",
        "model",
        "thinking_level",
        "duration_ms",
        "headline",
        "excerpt",
        "error",
        "usage",
    })
    if not append_record(key, started_line) then
        return false
    end
    if not append_record(key, settled_line) then
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Compaction / delete / cleanup
-- ---------------------------------------------------------------------------

---@param key string
---@return boolean
local function delete_path(key)
    local path = target_path(key)
    local ok, result, err, err_name = pcall(uv.fs_unlink, path)
    if not ok then
        return false
    end
    if result == true then
        return true
    end
    if is_enoent(err_name, err) then
        return true
    end
    return false
end

---@param path string
---@param content string
---@return boolean
local function write_atomic(path, content)
    local dir = parent_dir(path)
    if dir and not ensure_dir(dir) then
        return false
    end
    local pid = process_id()
    local tmp = nil
    local fd = nil
    for attempt = 0, MAX_TEMP_ATTEMPTS - 1 do
        local candidate = path .. ".tmp." .. pid
        if attempt > 0 then
            candidate = candidate .. "." .. tostring(attempt)
        end
        local ok_open, opened, open_err, open_name = pcall(uv.fs_open, candidate, "wx", 384)
        if not ok_open then
            break
        end
        if opened then
            tmp = candidate
            fd = opened
            break
        end
        if not (open_name == "EEXIST" or (type(open_err) == "string" and open_err:find("EEXIST", 1, true))) then
            break
        end
    end
    if not fd or not tmp then
        return false
    end
    local function fail()
        if fd ~= nil then
            pcall(uv.fs_close, fd)
            fd = nil
        end
        if tmp ~= nil then
            pcall(uv.fs_unlink, tmp)
            tmp = nil
        end
        return false
    end
    if not write_all(fd, content, false) then
        return fail()
    end
    local ok_sync, synced = pcall(uv.fs_fsync, fd)
    if not ok_sync or synced == nil or synced == false then
        return fail()
    end
    local ok_close, closed = pcall(uv.fs_close, fd)
    fd = nil
    if not ok_close or closed == nil or closed == false then
        if tmp ~= nil then
            pcall(uv.fs_unlink, tmp)
            tmp = nil
        end
        return false
    end
    local ok_rename, renamed = pcall(uv.fs_rename, tmp, path)
    if not ok_rename or renamed ~= true then
        if tmp ~= nil then
            pcall(uv.fs_unlink, tmp)
        end
        return false
    end
    tmp = nil
    return true
end

---@param key string
---@return boolean
local function compact_impl(key)
    local result, status = load_folded(key)
    if status == "error" or type(result) ~= "table" then
        return false
    end
    local path = target_path(key)
    ---@type string[]
    local encoded_lines = {}
    local encode_ok = true
    ---@param line table
    ---@return boolean
    local function push_line(line)
        local encoded = encode_line(line)
        if not encoded then
            encode_ok = false
            return false
        end
        encoded_lines[#encoded_lines + 1] = encoded
        return true
    end

    ---@type string[]
    local loop_ids = {}
    for id in pairs(result.loops) do
        loop_ids[#loop_ids + 1] = id
    end
    table.sort(loop_ids)
    for _, id in ipairs(loop_ids) do
        local meta = result.loops[id]
        local line = { type = "loop_meta", v = M.VERSION, loop_id = id, id = id }
        for field, value in pairs(meta) do
            if field ~= "id" and field ~= "type" and field ~= "v" and field ~= "loop_id" and value ~= nil then
                line[field] = value
            end
        end
        if not push_line(line) then
            return false
        end
    end

    ---@type string[]
    local round_loop_ids = {}
    for id in pairs(result.rounds) do
        round_loop_ids[#round_loop_ids + 1] = id
    end
    table.sort(round_loop_ids)
    for _, loop_id in ipairs(round_loop_ids) do
        ---@type pi.LoopHistoryRound[]
        local sorted = {}
        for i = 1, #result.rounds[loop_id] do
            sorted[i] = result.rounds[loop_id][i]
        end
        table.sort(sorted, function(a, b)
            local a_iter = is_finite_number(a.iteration) and a.iteration or 0
            local b_iter = is_finite_number(b.iteration) and b.iteration or 0
            if a_iter ~= b_iter then
                return a_iter < b_iter
            end
            return false
        end)
        for _, round in ipairs(sorted) do
            local round_loop_id = valid_loop_id(round.loop_id) and round.loop_id or loop_id
            local started = {
                type = "round_started",
                v = M.VERSION,
                loop_id = round_loop_id,
                iteration = round.iteration,
            }
            copy_fields(started, round, {
                "title",
                "round_session_id",
                "round_session_file",
                "session_id",
                "session_file",
                "workspace",
                "model",
                "thinking_level",
                "started_at",
            })
            if not push_line(started) then
                return false
            end
            local has_settled = round.settled_at ~= nil or (round.status ~= nil and round.status ~= "running")
            if has_settled then
                local settled = {
                    type = "round_settled",
                    v = M.VERSION,
                    loop_id = round_loop_id,
                    iteration = round.iteration,
                    status = (type(round.status) == "string" and round.status ~= "") and round.status or "completed",
                }
                copy_fields(settled, round, {
                    "title",
                    "round_session_id",
                    "round_session_file",
                    "session_id",
                    "session_file",
                    "workspace",
                    "model",
                    "thinking_level",
                    "started_at",
                    "settled_at",
                    "duration_ms",
                    "headline",
                    "excerpt",
                    "error",
                    "usage",
                    "backfilled",
                })
                if not push_line(settled) then
                    return false
                end
            end
        end
    end

    ---@type { event: pi.LoopHistoryEvent, order: integer }[]
    local flat_events = {}
    ---@type string[]
    local event_loop_ids = {}
    for id in pairs(result.events) do
        event_loop_ids[#event_loop_ids + 1] = id
    end
    table.sort(event_loop_ids)
    for _, id in ipairs(event_loop_ids) do
        for _, event in ipairs(result.events[id]) do
            flat_events[#flat_events + 1] = { event = event, order = #flat_events + 1 }
        end
    end
    table.sort(flat_events, function(a, b)
        local a_at = event_at_value(a.event)
        local b_at = event_at_value(b.event)
        if a_at ~= b_at then
            return a_at < b_at
        end
        return a.order < b.order
    end)
    for _, item in ipairs(flat_events) do
        local event = item.event
        local line = { type = "event", v = M.VERSION }
        for field, value in pairs(event) do
            if field ~= "type" and field ~= "v" and value ~= nil then
                line[field] = value
            end
        end
        if not push_line(line) then
            return false
        end
    end

    for _, id in ipairs(loop_ids) do
        local meta = result.loops[id]
        if meta.closed_at ~= nil then
            local line = {
                type = "loop_closed",
                v = M.VERSION,
                loop_id = id,
                closed_at = meta.closed_at,
            }
            copy_fields(line, meta, { "close_reason", "state", "title" })
            if not push_line(line) then
                return false
            end
        end
    end

    if not encode_ok then
        return false
    end
    if #encoded_lines == 0 then
        local deleted = delete_path(key)
        if deleted then
            append_counts[key] = nil
        end
        return deleted
    end
    local content = table.concat(encoded_lines, "\n") .. "\n"
    local written = write_atomic(path, content)
    if written then
        append_counts[key] = nil
    end
    return written
end

--- Atomically compact the ledger for `key`: read/fold, rewrite in canonical
--- order (loop_meta, started/settled round pairs, events in order, loop_closed)
--- through a temp file + fsync + rename, or delete the file when empty.
--- Returns false on invalid input or I/O/encode failure.
---@param key any
---@return boolean
function M.compact(key)
    if not valid_key(key) then
        return false
    end
    compacting[key] = true
    local ok_call, result = pcall(compact_impl, key)
    compacting[key] = nil
    return ok_call and result == true
end

--- Delete the ledger file for `key` (missing file counts as success).
---@param key any
---@return boolean
function M.delete(key)
    if not valid_key(key) then
        return false
    end
    local ok_call, deleted = pcall(delete_path, key)
    if ok_call and deleted == true then
        append_counts[key] = nil
        return true
    end
    return false
end

--- Delete every ledger in `keys` (string or string[]) and clear internal
--- append counters. Returns true only when every delete succeeded.
---@param keys string|string[]
---@return boolean
function M.cleanup(keys)
    ---@type any[]
    local list = {}
    if type(keys) == "string" then
        list[1] = keys
    elseif type(keys) == "table" then
        for _, key in ipairs(keys) do
            list[#list + 1] = key
        end
    else
        return false
    end
    local overall = true
    for _, key in ipairs(list) do
        if not M.delete(key) then
            overall = false
        end
    end
    append_counts = {}
    return overall
end

--- Placeholder stale-ledger sweep; the engine does not depend on it yet.
---@param _batch_size? integer
---@return integer scanned
---@return boolean ok
function M.sweep_stale(_batch_size)
    return 0, true
end

return M
