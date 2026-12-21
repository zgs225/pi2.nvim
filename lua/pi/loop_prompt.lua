--- Default prompt resolution for timed loops.
---
--- Pure Lua module: no I/O at load time, no top-level requires (config/notify
--- are resolved lazily at call time). Every call returns a usable prompt and
--- never throws for filesystem or validation failures.
---
--- Resolution order (each layer resolved lazily on every round):
---
--- 1. `<cwd>/.pi/loop.md`   project override (must not be a symlink)
--- 2. `<agent_dir>/loop.md`  user override (symlinks allowed)
--- 3. builtin prompt
---
--- Files are read with libuv only, bounded to a constant window of
--- `MAX_BYTES + 3 (BOM) + 64 KiB trim margin` raw bytes: BOM and surrounding
--- ASCII whitespace do not consume the `MAX_BYTES` content budget. A
--- missing/empty/whitespace-only file falls through silently. Problems that a
--- user can fix (non-regular files, unreadable files, invalid UTF-8, rejected
--- validation, truncation) warn once per path+stamp.

local uv = vim.uv or vim.loop

local M = {}

--- Maximum prompt size in bytes.
---@type integer
M.MAX_BYTES = 25000

--- Builtin fallback prompt.
---@type string
M.BUILTIN =
    "Continue the current task. Check for remaining work and make progress; if the task is complete, report that clearly."

---@class pi.LoopPrompt
---@field text string
---@field source "project"|"user"|"builtin"
---@field path? string
---@field truncated? boolean

---@class pi.LoopPromptLayerOpts
---@field path string
---@field source "project"|"user"
---@field allow_symlink boolean Whether the layer follows symlinks to a regular file
---@field validate? fun(text: string): string|nil

local BOM = "\239\187\191"
local BOM_BYTES = 3
local READ_CHUNK = 8192
-- Extra raw bytes read so BOM and leading/trailing whitespace stay outside the
-- trimmed content budget without turning the read into an unbounded scan.
local TRIM_MARGIN = 64 * 1024
local READ_LIMIT = M.MAX_BYTES + BOM_BYTES + TRIM_MARGIN

--- Test hook: pinned agent directory (`M._set_agent_dir`).
---@type string?
local agent_dir_override = nil

--- Warn-once marks keyed by `<path>\0<stamp>\0<kind>`.
---@type table<string, true>
local warned = {}

---@param fn function
---@param ... any
---@return any, string?
local function try(fn, ...)
    local ok, a, b = pcall(fn, ...)
    if not ok then
        return nil, tostring(a)
    end
    return a, b
end

---@param err any
---@return boolean
local function is_enoent(err)
    return type(err) == "string" and err:find("ENOENT", 1, true) ~= nil
end

---@param st any
---@return string
local function stamp_of(st)
    if type(st) ~= "table" then
        return ""
    end
    local mtime = st.mtime
    local sec, nsec = 0, 0
    if type(mtime) == "table" then
        sec = type(mtime.sec) == "number" and mtime.sec or 0
        nsec = type(mtime.nsec) == "number" and mtime.nsec or 0
    elseif type(mtime) == "number" then
        sec = mtime
    end
    local size = type(st.size) == "number" and st.size or 0
    return string.format("%d:%d:%d", size, sec, nsec)
end

---@param msg string
local function warn(msg)
    local ok, Notify = pcall(require, "pi.notify")
    if ok and type(Notify) == "table" and type(Notify.warn) == "function" then
        pcall(Notify.warn, msg)
        return
    end
    local level = 3
    if type(vim.log) == "table" and type(vim.log.levels) == "table" and vim.log.levels.WARN then
        level = vim.log.levels.WARN
    end
    pcall(vim.notify, msg, level)
end

---@param key string
---@param msg string
local function warn_once(key, msg)
    if warned[key] then
        return
    end
    warned[key] = true
    warn(msg)
end

---@param path string
---@return string
local function strip_trailing_slashes(path)
    if path == "" then
        return ""
    end
    local stripped = path:gsub("[/\\]+$", "")
    if stripped == "" then
        return path:sub(1, 1)
    end
    return stripped
end

---@param base string
---@param rel string
---@return string
local function join_path(base, rel)
    if base == "" then
        return rel
    end
    local last = base:sub(-1)
    if last == "/" or last == "\\" then
        return base .. rel
    end
    return base .. "/" .. rel
end

--- Normalize a cwd to an absolute path without trailing slashes.
---@param cwd any
---@return string?
local function normalize_cwd(cwd)
    if type(cwd) ~= "string" or cwd == "" then
        return nil
    end
    local absolute = cwd
    local ok, full = pcall(vim.fn.fnamemodify, cwd, ":p")
    if ok and type(full) == "string" and full ~= "" then
        absolute = full
    end
    if absolute:sub(1, 1) ~= "/" and not absolute:match("^%a:[/\\]") then
        local ok_cwd, process_cwd = pcall(uv.cwd)
        if ok_cwd and type(process_cwd) == "string" and process_cwd ~= "" then
            absolute = join_path(strip_trailing_slashes(process_cwd), absolute)
        end
    end
    absolute = strip_trailing_slashes(absolute)
    if absolute == "" then
        return nil
    end
    return absolute
end

--- Resolve the pi agent directory: override -> config -> env -> default.
---@return string
local function resolve_agent_dir()
    if type(agent_dir_override) == "string" and agent_dir_override ~= "" then
        return agent_dir_override
    end
    local ok, Config = pcall(require, "pi.config")
    if ok and type(Config) == "table" and type(Config.options) == "table" then
        local configured = Config.options.agent_dir
        if type(configured) == "string" and configured ~= "" then
            return configured
        end
    end
    local env = vim.env.PI_CODING_AGENT_DIR
    if type(env) == "string" and env ~= "" then
        return env
    end
    local ok_expand, expanded = pcall(vim.fn.expand, "~/.pi/agent")
    if ok_expand and type(expanded) == "string" and expanded ~= "" then
        return expanded
    end
    return "~/.pi/agent"
end

---@param b integer?
---@return boolean
local function is_cont(b)
    return b ~= nil and b >= 0x80 and b <= 0xBF
end

--- Strict UTF-8 validation: rejects malformed sequences, overlong encodings,
--- UTF-16 surrogates and code points above U+10FFFF.
---@param text string
---@return boolean
local function is_valid_utf8(text)
    local i, n = 1, #text
    while i <= n do
        local b1 = text:byte(i)
        if b1 < 0x80 then
            i = i + 1
        elseif b1 >= 0xC2 and b1 <= 0xDF then
            if not is_cont(text:byte(i + 1)) then
                return false
            end
            i = i + 2
        elseif b1 == 0xE0 then
            local b2 = text:byte(i + 1)
            if not (b2 and b2 >= 0xA0 and b2 <= 0xBF) or not is_cont(text:byte(i + 2)) then
                return false
            end
            i = i + 3
        elseif (b1 >= 0xE1 and b1 <= 0xEC) or b1 == 0xEE or b1 == 0xEF then
            if not is_cont(text:byte(i + 1)) or not is_cont(text:byte(i + 2)) then
                return false
            end
            i = i + 3
        elseif b1 == 0xED then
            local b2 = text:byte(i + 1)
            if not (b2 and b2 >= 0x80 and b2 <= 0x9F) or not is_cont(text:byte(i + 2)) then
                return false
            end
            i = i + 3
        elseif b1 == 0xF0 then
            local b2 = text:byte(i + 1)
            if
                not (b2 and b2 >= 0x90 and b2 <= 0xBF)
                or not is_cont(text:byte(i + 2))
                or not is_cont(text:byte(i + 3))
            then
                return false
            end
            i = i + 4
        elseif b1 >= 0xF1 and b1 <= 0xF3 then
            if not is_cont(text:byte(i + 1)) or not is_cont(text:byte(i + 2)) or not is_cont(text:byte(i + 3)) then
                return false
            end
            i = i + 4
        elseif b1 == 0xF4 then
            local b2 = text:byte(i + 1)
            if
                not (b2 and b2 >= 0x80 and b2 <= 0x8F)
                or not is_cont(text:byte(i + 2))
                or not is_cont(text:byte(i + 3))
            then
                return false
            end
            i = i + 4
        else
            return false
        end
    end
    return true
end

--- Cut `text` to at most `max_bytes` without splitting a UTF-8 character.
---@param text string
---@param max_bytes integer
---@return string
local function truncate_utf8(text, max_bytes)
    if #text <= max_bytes then
        return text
    end
    if max_bytes <= 0 then
        return ""
    end
    local n = max_bytes
    local start = n
    local steps = 0
    while start >= 1 and steps < 4 do
        local b = text:byte(start)
        if not b or not is_cont(b) then
            break
        end
        start = start - 1
        steps = steps + 1
    end
    local b = start >= 1 and text:byte(start) or nil
    local expected = 0
    if b then
        if b < 0x80 then
            expected = 1
        elseif b >= 0xC2 and b <= 0xDF then
            expected = 2
        elseif b >= 0xE0 and b <= 0xEF then
            expected = 3
        elseif b >= 0xF0 and b <= 0xF4 then
            expected = 4
        end
    end
    if expected == 0 then
        -- Invalid bytes at the boundary are kept up to the limit so the strict
        -- validator rejects the retained window instead of masking the defect.
        return text:sub(1, n)
    end
    if start + expected - 1 > n then
        return text:sub(1, start - 1)
    end
    return text:sub(1, n)
end

--- Read at most `READ_LIMIT` bytes from an open fd in bounded chunks and
--- verify with fstat that the descriptor is still a regular file.
---@param fd integer
---@return string?, string?
local function read_bounded_fd(fd)
    local fst, fstat_err = try(uv.fs_fstat, fd)
    if not fst then
        return nil, "cannot stat open file: " .. tostring(fstat_err or "unknown error")
    end
    if type(fst) ~= "table" or fst.type ~= "file" then
        return nil, "not a regular file"
    end
    local limit = READ_LIMIT
    local chunks = {}
    local total = 0
    while total < limit do
        local want = limit - total
        if want > READ_CHUNK then
            want = READ_CHUNK
        end
        local chunk, read_err = try(uv.fs_read, fd, want, total)
        if not chunk then
            return nil, "read failed: " .. tostring(read_err or "unknown error")
        end
        if type(chunk) ~= "string" then
            return nil, "read failed: unexpected data"
        end
        if #chunk == 0 then
            break
        end
        if #chunk > want then
            chunk = chunk:sub(1, want)
        end
        chunks[#chunks + 1] = chunk
        total = total + #chunk
    end
    return table.concat(chunks)
end

---@param opts pi.LoopPromptLayerOpts
---@return pi.LoopPrompt?
local function load_layer(opts)
    local path = opts.path
    local source = opts.source
    local st, stat_err
    if opts.allow_symlink then
        st, stat_err = try(uv.fs_stat, path)
    else
        st, stat_err = try(uv.fs_lstat, path)
    end
    if not st then
        if not is_enoent(stat_err) then
            warn_once(
                path .. "\0\0stat",
                "loop prompt: cannot inspect " .. path .. ": " .. tostring(stat_err or "unknown error")
            )
        end
        return nil
    end

    local stamp = stamp_of(st)
    if not opts.allow_symlink and type(st) == "table" and st.type == "link" then
        warn_once(path .. "\0" .. stamp .. "\0type", "loop prompt: ignoring project loop prompt symlink " .. path)
        return nil
    end
    if type(st) ~= "table" or st.type ~= "file" then
        warn_once(path .. "\0" .. stamp .. "\0type", "loop prompt: ignoring " .. path .. " (not a regular file)")
        return nil
    end

    local fd, open_err = try(uv.fs_open, path, "r", 420)
    if not fd then
        warn_once(
            path .. "\0" .. stamp .. "\0read",
            "loop prompt: cannot read " .. path .. ": " .. tostring(open_err or "open failed")
        )
        return nil
    end

    local raw, read_err = read_bounded_fd(fd)
    try(uv.fs_close, fd)
    if not raw then
        warn_once(
            path .. "\0" .. stamp .. "\0read",
            "loop prompt: cannot read " .. path .. ": " .. tostring(read_err or "read failed")
        )
        return nil
    end

    if raw:sub(1, 3) == BOM then
        raw = raw:sub(4)
    end
    local text = vim.trim(raw)
    if text == "" then
        return nil
    end

    local truncated = false
    if #text > M.MAX_BYTES then
        text = truncate_utf8(text, M.MAX_BYTES)
        truncated = true
        warn_once(
            path .. "\0" .. stamp .. "\0truncated",
            string.format("loop prompt: %s exceeds %d bytes; using the first %d bytes", path, M.MAX_BYTES, M.MAX_BYTES)
        )
    end

    if not is_valid_utf8(text) then
        warn_once(path .. "\0" .. stamp .. "\0utf8", "loop prompt: ignoring " .. path .. " (invalid UTF-8)")
        return nil
    end

    if opts.validate ~= nil then
        local ok_validate, validation_err = pcall(opts.validate, text)
        if not ok_validate then
            validation_err = tostring(validation_err)
        end
        if validation_err ~= nil then
            warn_once(
                path .. "\0" .. stamp .. "\0validate",
                "loop prompt: ignoring " .. path .. ": " .. tostring(validation_err)
            )
            return nil
        end
    end

    return {
        text = text,
        source = source,
        path = path,
        truncated = truncated or nil,
    }
end

---@param opts pi.LoopPromptLayerOpts
---@return pi.LoopPrompt?
local function try_load_layer(opts)
    local ok, result = pcall(load_layer, opts)
    if ok and type(result) == "table" then
        return result
    end
    return nil
end

---@param cwd string|nil
---@param validate? fun(text: string): string|nil
---@return pi.LoopPrompt
local function resolve_impl(cwd, validate)
    local normalized_cwd = normalize_cwd(cwd)
    if normalized_cwd then
        local project_result = try_load_layer({
            path = join_path(normalized_cwd, ".pi/loop.md"),
            source = "project",
            allow_symlink = false,
            validate = validate,
        })
        if project_result then
            return project_result
        end
    end

    local agent_dir = resolve_agent_dir()
    local user_result = try_load_layer({
        path = join_path(strip_trailing_slashes(agent_dir), "loop.md"),
        source = "user",
        allow_symlink = true,
        validate = validate,
    })
    if user_result then
        return user_result
    end

    return {
        text = M.BUILTIN,
        source = "builtin",
    }
end

--- Resolve the default loop prompt for a workspace.
---
--- Always returns a usable prompt: a project or user override when one passes
--- validation, otherwise the builtin prompt. Never throws for I/O errors.
---@param cwd string|nil
---@param validate? fun(text: string): string|nil
---@return pi.LoopPrompt
function M.resolve(cwd, validate)
    local ok, result = pcall(resolve_impl, cwd, validate)
    if ok and type(result) == "table" and type(result.text) == "string" and type(result.source) == "string" then
        return result
    end
    return {
        text = M.BUILTIN,
        source = "builtin",
    }
end

--- Test hook: pin the agent directory used for the user layer.
---@param dir string|nil
function M._set_agent_dir(dir)
    if type(dir) == "string" and dir ~= "" then
        agent_dir_override = dir
    else
        agent_dir_override = nil
    end
end

--- Test hook: clear the agent directory override and warn-once state.
function M._reset()
    agent_dir_override = nil
    warned = {}
end

return M
