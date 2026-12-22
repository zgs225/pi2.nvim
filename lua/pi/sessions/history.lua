local M = {}

local Config = require("pi.config")
local HistoryCache = require("pi.sessions.history_cache")

---@class pi.SessionInfo
---@field id string            session id from header
---@field path string          absolute path to .jsonl file
---@field timestamp string     ISO timestamp from header
---@field modified number      file mtime (for sorting)
---@field first_message string first user message (truncated)
---@field name? string         display name from session_info entry
---@field cwd? string          working directory recorded in the session header (nil when the session did not store one)
---@field _pending? boolean    header-only metadata: first_message and name are not loaded yet (`list_fast`)

--- Resolve the pi agent directory.
---@return string
local function get_agent_dir()
    if Config.options.agent_dir then
        return Config.options.agent_dir
    end
    local env = vim.env.PI_CODING_AGENT_DIR
    if env and env ~= "" then
        return env
    end
    return vim.fn.expand("~/.pi/agent")
end

---@param ... string
---@return string
local function join_path(...)
    local parts = { ... }
    local path = parts[1] or ""
    local sep = package.config:sub(1, 1)
    for i = 2, #parts do
        local part = parts[i] or ""
        if part ~= "" then
            path = path:gsub("[\\/]+$", "") .. sep .. part:gsub("^[\\/]+", "")
        end
    end
    return path
end

--- Encode a cwd path into the directory name format pi uses.
--- e.g. "/Users/Alex/Dev/project" → "--Users-Alex-Dev-project--"
--- e.g. "C:\\Users\\Alex\\Dev\\project" → "--C--Users-Alex-Dev-project--"
---@param cwd string
---@return string
local function encode_cwd(cwd)
    local encoded = cwd:gsub("^[\\/]", ""):gsub("[\\/:]", "-")
    return "--" .. encoded .. "--"
end

--- Resolve a workspace cwd to the canonical form pi encodes into a directory
--- name. An explicit cwd (a session's own working directory, possibly a git
--- worktree) is expanded and symlink-resolved so it matches the path the pi
--- process reports; an unusable value falls back to Neovim's cwd, which keeps
--- the historical single-workspace behaviour.
---@param cwd? string
---@return string
local function resolve_cwd(cwd)
    if type(cwd) ~= "string" or vim.trim(cwd) == "" then
        return vim.fn.getcwd()
    end
    local path = vim.trim(cwd)
    local is_absolute = path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil or path:sub(1, 2) == "\\\\"
    if not is_absolute then
        path = vim.fn.fnamemodify(path, ":p")
    end
    return vim.fs.normalize(vim.uv.fs_realpath(path) or path)
end

--- Sessions directory for a workspace cwd.
---
--- pi groups session files by the working directory a session runs in, so a
--- worktree session lives in a different directory than a session started in
--- the main checkout. Callers pass the session's own cwd; omitting it keeps
--- the process-cwd behaviour used by single-workspace callers.
---@param cwd? string workspace cwd (default: Neovim's current cwd)
---@return string
function M.get_sessions_dir(cwd)
    local agent_dir = get_agent_dir()
    return join_path(agent_dir, "sessions", encode_cwd(resolve_cwd(cwd)))
end

--- Decode a line if it is a `session_info` entry carrying a non-empty name.
---@param line string
---@return string? name trimmed display name, or nil
local function session_info_name(line)
    if not line:find('"session_info"', 1, true) then
        return nil
    end
    local lok, entry = pcall(vim.json.decode, line)
    if lok and entry and entry.type == "session_info" and type(entry.name) == "string" and entry.name ~= "" then
        return entry.name:match("^%s*(.-)%s*$") -- trim
    end
    return nil
end

--- The directory a session header records.
---
--- Sessions written by older pi versions may omit it (or store ""), so the answer
--- is nil rather than an empty string: callers keep their current workspace then.
---@param header table decoded session header
---@return string?
local function session_header_cwd(header)
    local cwd = header.cwd
    if type(cwd) ~= "string" or vim.trim(cwd) == "" then
        return nil
    end
    return cwd
end

--- Parse a .jsonl session file: read header + first user message + latest name.
---@param path string
---@return pi.SessionInfo?
function M.parse(path)
    local file = io.open(path, "r")
    if not file then
        return nil
    end

    local header_line = file:read("*l")
    if not header_line or header_line == "" then
        file:close()
        return nil
    end
    local ok, header = pcall(vim.json.decode, header_line)
    if not ok or not header or header.type ~= "session" then
        file:close()
        return nil
    end

    -- Single forward pass over the buffered file. The first user message sits
    -- near the top, so stop decoding message lines once it is found. The latest
    -- session name can appear anywhere (latest wins), so every line is visited,
    -- but only rare, small `session_info` lines are JSON-decoded — huge message
    -- and tool-output lines are skipped via a cheap substring prefilter. This
    -- keeps listing I/O-bound rather than decode-bound for multi-MB sessions
    -- (the previous full JSON-decode of every line made it take many seconds).
    local first_message = ""
    local name = nil
    for line in file:lines() do
        if first_message == "" and line:find('"message"', 1, true) then
            local lok, entry = pcall(vim.json.decode, line)
            if lok and entry and entry.type == "message" then
                local msg = entry.message
                if msg and msg.role == "user" then
                    local content = msg.content
                    if type(content) == "string" then
                        first_message = content
                    elseif type(content) == "table" then
                        for _, part in ipairs(content) do
                            if type(part) == "table" and part.type == "text" then
                                first_message = part.text or ""
                                break
                            end
                        end
                    end
                end
            end
        end
        local entry_name = session_info_name(line)
        if entry_name then
            name = entry_name
        end
    end
    file:close()

    -- Truncate to single line, max 80 chars
    first_message = first_message:gsub("\n", " "):sub(1, 80)

    return {
        path = path,
        id = header.id or "",
        timestamp = header.timestamp or "",
        modified = vim.fn.getftime(path),
        first_message = first_message,
        name = name,
        cwd = session_header_cwd(header),
    }
end

--- Read ONLY the first line of a session file and build a minimal SessionInfo.
---
--- `:PiResume` renders its picker from header metadata first and fills the first
--- user message and display name in later, so the full pass over a multi-MB
--- transcript (what `parse` costs) can stay off the keypress. The returned info
--- carries `_pending = true`: its `first_message` is "" and its `name` is nil
--- because they were deliberately not read.
---
--- `stat` lets a caller that already stat()ed the file hand the result in, so the
--- modified time costs no extra syscall (`getftime` remains the fallback).
---@param path string
---@param stat? pi.StatResult pre-fetched `fs_stat` of `path`
---@return pi.SessionInfo? info minimal header info; nil when the header is missing or invalid
function M.read_header(path, stat)
    local file = io.open(path, "r")
    if not file then
        return nil
    end
    local header_line = file:read("*l")
    file:close()
    if not header_line or header_line == "" then
        return nil
    end
    local ok, header = pcall(vim.json.decode, header_line)
    if not ok or type(header) ~= "table" or header.type ~= "session" then
        return nil
    end

    local modified = nil
    local mtime = type(stat) == "table" and stat.mtime or nil
    if type(mtime) == "table" then
        modified = tonumber(mtime.sec)
    end
    if not modified then
        modified = vim.fn.getftime(path)
    end

    return {
        path = path,
        id = header.id or "",
        timestamp = header.timestamp or "",
        modified = modified,
        first_message = "",
        name = nil,
        cwd = session_header_cwd(header),
        _pending = true,
    }
end

--- Find a session file by id without scanning every session.
---
--- pi core names session files `<timestamp>_<id>.jsonl`, so a filename glob
--- resolves the path with one readdir and no file reads (a full `list()`
--- parses every file's lines and costs seconds on large session dirs). The
--- glob hit is still verified against the header id before it is returned.
--- Falls back to a full `list()` scan when no filename matches (files written
--- by other tools, or a naming convention that stops holding) — the fallback
--- preserves the old `list()`-scan semantics exactly, including picking the
--- newest file when several share an id.
---@param id string
---@param cwd? string workspace cwd to search (default: Neovim's current cwd)
---@return pi.SessionInfo?
function M.find_by_id(id, cwd)
    if type(id) ~= "string" or id == "" then
        return nil
    end
    local dir = M.get_sessions_dir(cwd)
    local files = vim.fn.glob(join_path(dir, "*_" .. id .. ".jsonl"), false, true)
    ---@type pi.SessionInfo?
    local best = nil
    for _, file in ipairs(files) do
        local info = M.parse(file)
        if info and info.id == id and (best == nil or info.modified > best.modified) then
            best = info
        end
    end
    if best then
        return best
    end
    for _, info in ipairs(M.list(cwd)) do
        if info.id == id then
            return info
        end
    end
    return nil
end

--- Sort newest first (the comparator every listing and picker uses).
---@param sessions pi.SessionInfo[]
---@return pi.SessionInfo[] sorted in place
local function sort_by_modified(sessions)
    table.sort(sessions, function(a, b)
        return a.modified > b.modified
    end)
    return sessions
end

--- List all sessions for a workspace cwd, sorted by modified time (newest first).
---
--- Cache-aware: `parse` is the expensive half (a full pass over every transcript),
--- so each file's metadata is validated against its stat fingerprint in
--- `pi.sessions.history_cache` and reused while the file is untouched. A cold
--- directory still parses every file once and writes the cache for the next warm
--- listing; a file whose stat cannot be read keeps the old always-parse
--- behaviour, so a permission or platform oddity can never hide a session.
---@param cwd? string workspace cwd (default: Neovim's current cwd)
---@return pi.SessionInfo[]
function M.list(cwd)
    local dir = M.get_sessions_dir(cwd)
    ---@type string[]
    local files = vim.fn.glob(join_path(dir, "*.jsonl"), false, true)
    local cache = HistoryCache.load(dir)
    ---@type table<string, boolean>
    local present = {}
    ---@type pi.SessionInfo[]
    local sessions = {}
    for _, file in ipairs(files) do
        present[file] = true
        local stat = HistoryCache.stat(file)
        local info = cache:get(file, stat)
        if not info then
            -- `M.parse`, not a local: specs stub the module field (G20-friendly).
            info = M.parse(file)
            if info and stat then
                cache:put(file, stat, info)
            end
        end
        if info then
            sessions[#sessions + 1] = info
        end
    end
    cache:prune(present)
    cache:save() -- no-op unless something changed
    return sort_by_modified(sessions)
end

--- List all sessions for a workspace cwd from cache + headers only.
---
--- The resume picker can draw a row from the header alone (id, timestamp, cwd,
--- modified) and fill the first user message / display name in afterwards, so this
--- listing never runs `parse` for a file whose header is valid: a cached entry is
--- used as is, and everything else costs one `fs_stat` + one line of I/O. The
--- returned entries that still need filling carry `_pending = true` and are named
--- in `pending_paths`; a header that cannot be read falls back to a full `parse`
--- (and is cached) so a session never disappears from the list.
---
--- Header-only entries are deliberately NOT cached: caching them would make the
--- next `list` report an empty first message and no name as if they were parsed.
---@param cwd? string workspace cwd (default: Neovim's current cwd)
---@return pi.SessionInfo[] sessions newest first
---@return string[] pending_paths files whose metadata is still header-only
function M.list_fast(cwd)
    local dir = M.get_sessions_dir(cwd)
    ---@type string[]
    local files = vim.fn.glob(join_path(dir, "*.jsonl"), false, true)
    local cache = HistoryCache.load(dir)
    ---@type table<string, boolean>
    local present = {}
    ---@type pi.SessionInfo[]
    local sessions = {}
    ---@type string[]
    local pending_paths = {}
    for _, file in ipairs(files) do
        present[file] = true
        local stat = HistoryCache.stat(file)
        local info = cache:get(file, stat)
        if not info and stat then
            info = M.read_header(file, stat)
            if info then
                pending_paths[#pending_paths + 1] = file
            end
        end
        if not info then
            info = M.parse(file) -- vanished file, unreadable header, or no stat
            if info and stat then
                cache:put(file, stat, info)
            end
        end
        if info then
            sessions[#sessions + 1] = info
        end
    end
    cache:prune(present)
    cache:save() -- no-op unless the prune (or a parse fallback) changed something
    return sort_by_modified(sessions), pending_paths
end

return M
