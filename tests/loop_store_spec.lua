-- Unit tests for pi.loop_store (per-session JSON loop persistence).
-- Hermetic: every case runs against a temp base dir via _set_base_dir/_reset.

local Store = require("pi.loop_store")
local Config = require("pi.config")

local uv = vim.uv or vim.loop

local original_notify = package.loaded["pi.notify"]
local original_defer_fn = vim.defer_fn
local notify_log = {}

local IO_FUNCS = {
    "fs_open",
    "fs_close",
    "fs_read",
    "fs_write",
    "fs_fstat",
    "fs_stat",
    "fs_lstat",
    "fs_mkdir",
    "fs_rename",
    "fs_unlink",
    "fs_opendir",
    "fs_readdir",
    "fs_closedir",
    "fs_fsync",
    "fs_realpath",
    "fs_ftruncate",
    "fs_utime",
}

---@param path string
---@return string?
local function read_file(path)
    local fd = uv.fs_open(path, "r", 438)
    if not fd then
        return nil
    end
    local st = uv.fs_fstat(fd)
    local data = st and uv.fs_read(fd, st.size, 0) or nil
    uv.fs_close(fd)
    return data
end

---@param path string
---@param body string
local function write_file(path, body)
    local dir = path:match("^(.*)/[^/]+$")
    if dir and dir ~= "" then
        vim.fn.mkdir(dir, "p")
    end
    local fd = assert(uv.fs_open(path, "w", 420))
    assert(uv.fs_write(fd, body, 0))
    assert(uv.fs_close(fd))
end

---@param path string
---@return boolean
local function exists(path)
    return uv.fs_stat(path) ~= nil
end

---@param path string
---@return boolean
local function is_dir(path)
    local st = uv.fs_stat(path)
    return st ~= nil and st.type == "directory"
end

---@param dir string
---@return string[]
local function list_dir(dir)
    local names = {}
    local handle = uv.fs_opendir(dir, nil, 1024)
    if not handle then
        return names
    end
    while true do
        local entries = uv.fs_readdir(handle, nil)
        if not entries or #entries == 0 then
            break
        end
        for _, entry in ipairs(entries) do
            names[#names + 1] = entry.name
        end
    end
    uv.fs_closedir(handle)
    table.sort(names)
    return names
end

---@param path string
---@param seconds integer
local function set_mtime(path, seconds)
    assert(uv.fs_utime(path, seconds, seconds))
end

---@param dir string
---@param name string
---@param body string
---@param mtime_seconds? integer
---@return string
local function make_file(dir, name, body, mtime_seconds)
    local path = dir .. "/" .. name
    write_file(path, body)
    if mtime_seconds then
        set_mtime(path, mtime_seconds)
    end
    return path
end

local function install_notify_stub()
    notify_log = {}
    package.loaded["pi.notify"] = {
        info = function(message)
            notify_log[#notify_log + 1] = { kind = "info", message = message }
        end,
        warn = function(message)
            notify_log[#notify_log + 1] = { kind = "warn", message = message }
        end,
        error = function(message)
            notify_log[#notify_log + 1] = { kind = "error", message = message }
        end,
    }
end

---@return integer
local function count_warns()
    local count = 0
    for _, entry in ipairs(notify_log) do
        if entry.kind == "warn" then
            count = count + 1
        end
    end
    return count
end

--- Count filesystem calls made by `fn` through the libuv `fs_*` API.
---@param fn fun()
---@return table<string, integer> counts
---@return integer total
local function with_io_count(fn)
    local counts = {}
    local originals = {}
    for _, name in ipairs(IO_FUNCS) do
        originals[name] = uv[name]
        if type(originals[name]) == "function" then
            counts[name] = 0
            uv[name] = function(...)
                counts[name] = counts[name] + 1
                return originals[name](...)
            end
        end
    end
    local results = { pcall(fn) }
    for _, name in ipairs(IO_FUNCS) do
        uv[name] = originals[name]
    end
    if not results[1] then
        error(results[2], 0)
    end
    local total = 0
    for _, count in pairs(counts) do
        total = total + count
    end
    return counts, total
end

local function sample_record(overrides)
    local record = {
        version = Store.VERSION,
        saved_at = 1700000000123,
        session_file = "/tmp/project/session.jsonl",
        session_id = "sess-1",
        cwd = "/tmp/project",
        loops = {
            ["deadbeef"] = {
                id = "deadbeef",
                prompt = "check deploy",
                prompt_source = "literal",
                interval_ms = 600000,
                created_at = 1700000000000,
                expires_at = 1700006000000,
                max_iterations = 3,
                iterations = 1,
                state = "waiting",
                next_due_at = 1700000300000,
                consecutive_failures = 0,
                until_marker = "DONE",
            },
        },
    }
    if overrides then
        for key, value in pairs(overrides) do
            record[key] = value
        end
    end
    return record
end

describe("pi.loop_store", function()
    local root
    local base
    local saved_home
    local saved_persist
    local saved_persist_dir

    before_each(function()
        Store._reset()
        install_notify_stub()
        saved_persist = Config.options.loop.persist
        saved_persist_dir = Config.options.loop.persist_dir
        Config.options.loop.persist = true
        Config.options.loop.persist_dir = nil
        saved_home = vim.env.HOME
        root = vim.fn.tempname()
        vim.fn.mkdir(root, "p")
        base = root .. "/loops"
        Store._set_base_dir(base)
    end)

    after_each(function()
        Store._reset()
        package.loaded["pi.notify"] = original_notify
        package.loaded["pi.config"] = Config
        package.loaded["pi.loop_store"] = Store
        vim.defer_fn = original_defer_fn
        Config.options.loop.persist = saved_persist
        Config.options.loop.persist_dir = saved_persist_dir
        if saved_home ~= nil then
            vim.env.HOME = saved_home
        end
        if root then
            pcall(vim.fn.delete, root, "rf")
        end
        root = nil
        base = nil
    end)

    describe("enabled", function()
        it("defaults to enabled when missing or not false", function()
            Config.options.loop.persist = nil
            assert.is_true(Store.enabled())
            Config.options.loop.persist = true
            assert.is_true(Store.enabled())
            Config.options.loop.persist = 0
            assert.is_true(Store.enabled())
            Config.options.loop.persist = "false"
            assert.is_true(Store.enabled())
        end)

        it("disables only on explicit false", function()
            Config.options.loop.persist = false
            assert.is_false(Store.enabled())
            Config.options.loop.persist = true
            assert.is_true(Store.enabled())
        end)

        it("reads config at call time", function()
            Config.options.loop.persist = false
            assert.is_false(Store.enabled())
            Config.options.loop.persist = nil
            assert.is_true(Store.enabled())
        end)

        it("defaults to enabled when config or loop options are missing", function()
            local saved_config_mod = package.loaded["pi.config"]
            local saved_notify_mod = package.loaded["pi.notify"]
            local results = {}
            package.loaded["pi.config"] = {}
            results[1] = Store.enabled()
            package.loaded["pi.config"] = { options = {} }
            results[2] = Store.enabled()
            package.loaded["pi.config"] = { options = { loop = {} } }
            results[3] = Store.enabled()
            package.loaded["pi.config"] = saved_config_mod
            package.loaded["pi.notify"] = saved_notify_mod
            assert.are.same({ true, true, true }, results)
        end)
    end)

    describe("base_dir", function()
        it("prefers the module override and strips trailing slashes", function()
            Config.options.loop.persist_dir = root .. "/from_config"
            Store._set_base_dir(root .. "/override/")
            assert.are.equal(root .. "/override", Store.base_dir())
        end)

        it("uses configured persist_dir when override is cleared", function()
            Store._set_base_dir(nil)
            Config.options.loop.persist_dir = root .. "//a/../cfg_dir/"
            assert.are.equal(root .. "/cfg_dir", Store.base_dir())
        end)

        it("expands a leading tilde in persist_dir and override", function()
            vim.env.HOME = root .. "/home"
            Store._set_base_dir(nil)
            Config.options.loop.persist_dir = "~/loops/"
            assert.are.equal(root .. "/home/loops", Store.base_dir())
            Store._set_base_dir("~/override/")
            assert.are.equal(root .. "/home/override", Store.base_dir())
        end)

        it("falls back to stdpath data/pi/loops for empty or non-string persist_dir", function()
            Store._set_base_dir(nil)
            for _, value in ipairs({ "", "   ", 42 }) do
                Config.options.loop.persist_dir = value
                assert.is_truthy(Store.base_dir():match("/pi/loops$"))
            end
            Config.options.loop.persist_dir = nil
            assert.is_truthy(Store.base_dir():match("/pi/loops$"))
        end)

        it("joins path(key) with a single slash", function()
            Store._set_base_dir(root .. "/ov/")
            assert.are.equal(root .. "/ov/0123456789abcdef.json", Store.path("0123456789abcdef"))
            assert.is_nil(Store.path(nil))
        end)
    end)

    describe("keys", function()
        it("normalizes paths lexically", function()
            assert.is_nil(Store.normalize_path(nil))
            assert.is_nil(Store.normalize_path(""))
            assert.is_nil(Store.normalize_path("   "))
            assert.are.equal("/tmp/a/c", Store.normalize_path("/tmp/a//b/../c/"))
            assert.are.equal("/", Store.normalize_path("/"))
            local cwd = uv.cwd() or vim.fn.getcwd()
            assert.are.equal(Store.normalize_path(cwd .. "/rel/x"), Store.normalize_path("rel/./x"))
            vim.env.HOME = root .. "/home"
            assert.are.equal(root .. "/home/hope", Store.normalize_path("~/hope"))
        end)

        it("derives deterministic file keys from the normalized session file", function()
            local normalized = Store.normalize_path("/tmp/project/session.jsonl")
            local key = Store.file_key("/tmp/project/session.jsonl")
            assert.is_string(key)
            assert.are.equal(16, #key)
            assert.is_truthy(key:match("^[0-9a-f]+$"))
            assert.are.equal(vim.fn.sha256(normalized):sub(1, 16), key)
            assert.are.equal(key, Store.file_key("/tmp/project/./sub/../session.jsonl"))
            assert.is_nil(Store.file_key(nil))
            assert.is_nil(Store.file_key(""))
        end)

        it("derives fallback keys from session id and cwd, rejecting tmp- ids", function()
            local normalized_cwd = Store.normalize_path("/tmp/project")
            local key = Store.fallback_key("sess-1", "/tmp/project")
            assert.is_string(key)
            assert.are.equal(16, #key)
            assert.is_truthy(key:match("^[0-9a-f]+$"))
            assert.are.equal(vim.fn.sha256("sess-1\0" .. normalized_cwd):sub(1, 16), key)
            assert.are.equal(key, Store.fallback_key("sess-1", "/tmp/project/"))
            assert.is_nil(Store.fallback_key("tmp-123", "/tmp/project"))
            assert.is_nil(Store.fallback_key("tmp-", "/tmp/project"))
            assert.is_nil(Store.fallback_key("", "/tmp/project"))
            assert.is_nil(Store.fallback_key(nil, "/tmp/project"))
            assert.is_nil(Store.fallback_key("sess-1", nil))
            assert.is_nil(Store.fallback_key("sess-1", ""))
        end)

        it("returns file and fallback keys and prefers the file key", function()
            local session = {
                session_file = "/tmp/project/session.jsonl",
                id = "sess-1",
                cwd = "/tmp/project",
            }
            local keys = Store.keys_for_session(session)
            assert.are.equal(Store.file_key("/tmp/project/session.jsonl"), keys.file)
            assert.are.equal(Store.fallback_key("sess-1", "/tmp/project"), keys.fallback)
            assert.are.equal(keys.file, Store.key_for_session(session))

            local fallback_only = Store.keys_for_session({ id = "sess-1", cwd = "/tmp/project" })
            assert.is_nil(fallback_only.file)
            assert.are.equal(Store.fallback_key("sess-1", "/tmp/project"), fallback_only.fallback)
            assert.are.equal(fallback_only.fallback, Store.key_for_session({ id = "sess-1", cwd = "/tmp/project" }))

            assert.are.same({}, Store.keys_for_session({ id = "tmp-1", cwd = "/tmp/project" }))
            assert.is_nil(Store.key_for_session({ id = "tmp-1", cwd = "/tmp/project" }))
            assert.are.same({}, Store.keys_for_session(nil))
            assert.is_nil(Store.key_for_session(nil))
        end)

        it("reads only session_file, id and cwd", function()
            local proxied = setmetatable({
                session_file = "/tmp/project/session.jsonl",
                id = "sess-1",
                cwd = "/tmp/project",
            }, {
                __index = function(_, field)
                    error("keys_for_session read unexpected field: " .. tostring(field))
                end,
            })
            local keys = Store.keys_for_session(proxied)
            assert.is_string(keys.file)
            assert.is_string(keys.fallback)
            assert.are.equal(keys.file, Store.key_for_session(proxied))
        end)

        it("performs zero filesystem I/O for key helpers", function()
            local session = { session_file = "/tmp/project/session.jsonl", id = "sess-1", cwd = "/tmp/project" }
            local normalized, file_key, fallback, keys, preferred, path
            local counts, total = with_io_count(function()
                normalized = Store.normalize_path("/tmp/a//b/../c/")
                file_key = Store.file_key("/tmp/project/session.jsonl")
                fallback = Store.fallback_key("sess-1", "/tmp/project")
                keys = Store.keys_for_session(session)
                preferred = Store.key_for_session(session)
                path = Store.path("0123456789abcdef")
            end)
            assert.are.equal(0, total)
            assert.are.equal(0, counts.fs_open or 0)
            assert.are.equal("/tmp/a/c", normalized)
            assert.is_string(file_key)
            assert.is_string(fallback)
            assert.are.equal(file_key, keys.file)
            assert.are.equal(file_key, preferred)
            assert.are.equal(base .. "/0123456789abcdef.json", path)
        end)
    end)

    describe("clock conversion", function()
        it("converts with the paired reference formula and round-trips", function()
            local mono_ref, wall_ref = 500, 1700000000000
            assert.are.equal(wall_ref + 500, Store.mono_to_wall(1000, mono_ref, wall_ref))
            assert.are.equal(1000, Store.wall_to_mono(wall_ref + 500, mono_ref, wall_ref))
            local t = 61000
            local wall = Store.mono_to_wall(t, mono_ref, wall_ref)
            assert.are.equal(t, Store.wall_to_mono(wall, mono_ref, wall_ref))
        end)

        it("applies clock drift between save and load references", function()
            local m0, w0 = 1000, 1700000000000
            local t = 65000
            local wall = Store.mono_to_wall(t, m0, w0)
            local m1, w1 = 200000, w0 + 123456
            local restored = Store.wall_to_mono(wall, m1, w1)
            assert.are.equal(m1 + (t - m0) - (w1 - w0), restored)
            assert.are_not.equal(t, restored)
        end)

        it("does not read the system clock", function()
            local saved_os_time = os.time
            local saved_gettimeofday = uv.gettimeofday
            os.time = function()
                error("os.time must not be called")
            end
            uv.gettimeofday = function()
                error("uv.gettimeofday must not be called")
            end
            local wall, mono = Store.mono_to_wall(1000, 500, 1700000000000)
            if type(wall) == "number" then
                mono = Store.wall_to_mono(wall, 500, 1700000000000)
            end
            os.time = saved_os_time
            uv.gettimeofday = saved_gettimeofday
            assert.are.equal(1700000000500, wall)
            assert.are.equal(1000, mono)
        end)

        it("returns nil without throwing for invalid inputs", function()
            assert.is_nil(Store.mono_to_wall(nil, 1, 2))
            assert.is_nil(Store.mono_to_wall(1, "x", 2))
            assert.is_nil(Store.wall_to_mono(0 / 0, 1, 2))
            assert.is_nil(Store.wall_to_mono(1, nil, 2))
        end)
    end)

    describe("read", function()
        it("returns missing silently without creating the base directory", function()
            local key = "0123456789abcdef"
            local record, kind
            local counts, total = with_io_count(function()
                record, kind = Store.read(key)
            end)
            assert.is_nil(record)
            assert.are.equal("missing", kind)
            assert.are.equal(0, count_warns())
            assert.are.equal(1, counts.fs_open or 0)
            assert.are.equal(1, total)
            assert.is_nil(uv.fs_stat(base))
        end)

        it("performs zero I/O when disabled", function()
            Config.options.loop.persist = false
            local key = "0123456789abcdef"
            local path = Store.path(key)
            write_file(path, "keep me")
            local record, kind, w_ok, w_err, d_ok, d_err, q_ok, q_err, sweep_res
            local counts, total = with_io_count(function()
                record, kind = Store.read(key)
                w_ok, w_err = Store.write(key, sample_record())
                d_ok, d_err = Store.delete(key)
                q_ok, q_err = Store.quarantine(key)
                sweep_res = Store.sweep_once()
            end)
            assert.are.equal(0, total)
            assert.is_nil(record)
            assert.are.equal("disabled", kind)
            assert.is_true(w_ok)
            assert.is_nil(w_err)
            assert.is_true(d_ok)
            assert.is_nil(d_err)
            assert.is_true(q_ok)
            assert.is_nil(q_err)
            assert.are.same({ scanned = 0, removed = 0, done = true }, sweep_res)
            assert.are.equal("keep me", read_file(path))
            assert.are.equal(0, count_warns())
        end)

        it("performs zero I/O for nil or invalid keys", function()
            local r1, k1, r2, k2, r3, k3, r4, k4
            local w_ok, w_err, d_ok, d_err, q_ok, q_err, path
            local counts, total = with_io_count(function()
                r1, k1 = Store.read(nil)
                r2, k2 = Store.read("")
                r3, k3 = Store.read("../escape")
                r4, k4 = Store.read("ABCDEF")
                w_ok, w_err = Store.write(nil, sample_record())
                d_ok, d_err = Store.delete(nil)
                q_ok, q_err = Store.quarantine(nil)
                path = Store.path(nil)
            end)
            assert.are.equal(0, total)
            assert.is_nil(r1)
            assert.is_nil(k1)
            assert.is_nil(r2)
            assert.is_nil(k2)
            assert.is_nil(r3)
            assert.is_nil(k3)
            assert.is_nil(r4)
            assert.is_nil(k4)
            assert.is_true(w_ok)
            assert.is_nil(w_err)
            assert.is_true(d_ok)
            assert.is_nil(d_err)
            assert.is_true(q_ok)
            assert.is_nil(q_err)
            assert.is_nil(path)
        end)

        it("quarantines corrupt JSON, warns once, and _reset clears warn state", function()
            local key = "0011223344556677"
            local path = Store.path(key)
            write_file(path, "{bad json")
            local record, kind = Store.read(key)
            assert.is_nil(record)
            assert.are.equal("corrupt", kind)
            assert.is_nil(uv.fs_stat(path))
            assert.are.equal("{bad json", read_file(path .. ".corrupt"))
            assert.are.equal(1, count_warns())

            write_file(path, "{also bad")
            local record2, kind2 = Store.read(key)
            assert.is_nil(record2)
            assert.are.equal("corrupt", kind2)
            assert.are.equal(1, count_warns())
            assert.are.equal("{also bad", read_file(path .. ".corrupt"))

            Store._reset()
            Store._set_base_dir(base)
            write_file(path, "{third bad")
            local record3, kind3 = Store.read(key)
            assert.is_nil(record3)
            assert.are.equal("corrupt", kind3)
            assert.are.equal(2, count_warns())
        end)

        it("quarantines an unsupported version and preserves its content", function()
            local key = "abcdef0123456789"
            local path = Store.path(key)
            local body = vim.json.encode({ version = 2, loops = {} })
            write_file(path, body)
            local record, kind = Store.read(key)
            assert.is_nil(record)
            assert.are.equal("unsupported", kind)
            assert.is_nil(uv.fs_stat(path))
            assert.are.equal(body, read_file(path .. ".corrupt"))
            assert.are.equal(1, count_warns())

            write_file(path, body)
            local record2, kind2 = Store.read(key)
            assert.is_nil(record2)
            assert.are.equal("unsupported", kind2)
            assert.are.equal(1, count_warns())
        end)

        it("treats malformed JSON, wrong shapes and missing loops as corrupt", function()
            local cases = {
                { name = "malformed", body = "{not-json" },
                { name = "non-table", body = '"hello"' },
                { name = "missing-version", body = '{"loops":{}}' },
                { name = "missing-loops", body = '{"version":1}' },
                { name = "bad-loops-type", body = '{"version":1,"loops":"nope"}' },
                { name = "array-loops", body = '{"version":1,"loops":[1,2]}' },
            }
            for index, case in ipairs(cases) do
                local key = string.format("%016x", index)
                local path = Store.path(key)
                write_file(path, case.body)
                local record, kind = Store.read(key)
                assert.is_nil(record, case.name)
                assert.are.equal("corrupt", kind, case.name)
                assert.is_nil(uv.fs_stat(path), case.name .. " should be quarantined")
                assert.are.equal(case.body, read_file(path .. ".corrupt"), case.name .. " content preserved")
                assert.are.equal(index, count_warns(), case.name .. " warn count")
            end
        end)

        it("treats a non-regular file as corrupt and quarantines it", function()
            local key = "aaaabbbbccccdddd"
            local path = Store.path(key)
            vim.fn.mkdir(base, "p")
            assert(uv.fs_mkdir(path, 493))
            local record, kind = Store.read(key)
            assert.is_nil(record)
            assert.are.equal("corrupt", kind)
            assert.is_nil(uv.fs_stat(path))
            local st = uv.fs_stat(path .. ".corrupt")
            assert.is_not_nil(st)
            assert.are.equal("directory", st.type)
            assert.are.equal(1, count_warns())
        end)

        it("quarantines an oversize file without reading it", function()
            local key = "1234567890abcdef"
            local path = Store.path(key)
            vim.fn.mkdir(base, "p")
            local fd = assert(uv.fs_open(path, "w", 420))
            local big = Store.MAX_FILE_BYTES + 4096
            assert(uv.fs_ftruncate(fd, big))
            assert(uv.fs_close(fd))
            local record, kind
            local counts, total = with_io_count(function()
                record, kind = Store.read(key)
            end)
            assert.is_nil(record)
            assert.are.equal("too_large", kind)
            assert.are.equal(0, counts.fs_read or 0)
            assert.is_true(total > 0)
            assert.is_nil(uv.fs_stat(path))
            local st = uv.fs_stat(path .. ".corrupt")
            assert.is_not_nil(st)
            assert.are.equal(big, st.size)
            assert.are.equal(1, count_warns())
        end)

        it("returns missing and does not create the base dir for cleared reads", function()
            Store._reset()
            Store._set_base_dir(root .. "/never")
            local record, kind = Store.read("0123456789abcdef")
            assert.is_nil(record)
            assert.are.equal("missing", kind)
            assert.is_nil(uv.fs_stat(root .. "/never"))
        end)
    end)

    describe("write", function()
        it("writes and reads back a record atomically and overwrites cleanly", function()
            local key = "0123456789abcdef"
            local record = sample_record()
            local ok, err = Store.write(key, record)
            assert.is_true(ok)
            assert.is_nil(err)
            local path = Store.path(key)
            assert.are.same({ key .. ".json" }, list_dir(base))
            local loaded, kind = Store.read(key)
            assert.is_nil(kind)
            assert.are.same(record, loaded)
            assert.are.equal(Store.VERSION, loaded.version)
            assert.is_true(loaded.version == 1)
            assert.are.equal(path, base .. "/" .. key .. ".json")

            local record2 = sample_record({
                saved_at = 1700000000999,
                loops = {
                    ["cafebabe"] = {
                        id = "cafebabe",
                        prompt = "second loop",
                        interval_ms = 60000,
                        state = "paused",
                    },
                },
            })
            local ok2, err2 = Store.write(key, record2)
            assert.is_true(ok2)
            assert.is_nil(err2)
            assert.are.same({ key .. ".json" }, list_dir(base))
            local loaded2, kind2 = Store.read(key)
            assert.is_nil(kind2)
            assert.are.same(record2, loaded2)

            local record3 = sample_record({ loops = {} })
            local ok3, err3 = Store.write(key, record3)
            assert.is_true(ok3)
            assert.is_nil(err3)
            local loaded3, kind3 = Store.read(key)
            assert.is_nil(kind3)
            assert.are.same(record3, loaded3)
            assert.is_nil(uv.fs_stat(path .. ".corrupt"))
            assert.are.equal(0, count_warns())
        end)

        it("creates missing nested base directories on write", function()
            Store._reset()
            local nested = root .. "/a/b/c"
            Store._set_base_dir(nested)
            local key = "0123456789abcdef"
            local ok, err = Store.write(key, sample_record())
            assert.is_true(ok)
            assert.is_nil(err)
            assert.is_true(is_dir(nested))
            local loaded = Store.read(key)
            assert.are.same(sample_record(), loaded)
        end)

        it("uses a counter suffix when the pid temp file already exists", function()
            local key = "0123456789abcdef"
            local path = Store.path(key)
            vim.fn.mkdir(base, "p")
            local pid = tostring(uv.os_getpid())
            local stale = path .. ".tmp." .. pid
            write_file(stale, "stale")
            local ok, err = Store.write(key, sample_record())
            assert.is_true(ok)
            assert.is_nil(err)
            assert.are.same(sample_record(), Store.read(key))
            assert.are.equal("stale", read_file(stale))
            assert.are.same({ key .. ".json", key .. ".json.tmp." .. pid }, list_dir(base))
        end)

        it("returns false, cleans up and warns once when encoding fails", function()
            local key = "0123456789abcdef"
            local bad_record = sample_record()
            bad_record.loops["deadbeef"].bad = function() end
            local ok, err = Store.write(key, bad_record)
            assert.is_false(ok)
            assert.is_string(err)
            assert.are.equal(1, count_warns())
            local ok2, err2 = Store.write(key, bad_record)
            assert.is_false(ok2)
            assert.is_string(err2)
            assert.are.equal(1, count_warns())
            assert.is_nil(uv.fs_stat(Store.path(key)))
            assert.are.same({}, list_dir(base))
        end)

        it("returns false and cleans up temp files when rename fails", function()
            local key = "0123456789abcdef"
            local path = Store.path(key)
            vim.fn.mkdir(path, "p")
            local ok, err = Store.write(key, sample_record())
            assert.is_false(ok)
            assert.is_string(err)
            assert.are.equal(1, count_warns())
            local ok2 = Store.write(key, sample_record())
            assert.is_false(ok2)
            assert.are.equal(1, count_warns())
            assert.are.same({ key .. ".json" }, list_dir(base))
            local st = uv.fs_stat(path)
            assert.is_not_nil(st)
            assert.are.equal("directory", st.type)
        end)

        it("returns false and warns once when the base dir cannot be created", function()
            local blocker = root .. "/blocker"
            write_file(blocker, "not a directory")
            Store._reset()
            Store._set_base_dir(blocker .. "/loops")
            local key = "0123456789abcdef"
            local ok, err = Store.write(key, sample_record())
            assert.is_false(ok)
            assert.is_string(err)
            assert.are.equal(1, count_warns())
            local ok2 = Store.write(key, sample_record())
            assert.is_false(ok2)
            assert.are.equal(1, count_warns())
            assert.is_nil(uv.fs_stat(blocker .. "/loops"))
        end)

        it("refuses non-table records without creating temp files", function()
            local key = "0123456789abcdef"
            local ok, err = Store.write(key, "not a table")
            assert.is_false(ok)
            assert.is_string(err)
            assert.are.equal(1, count_warns())
            assert.is_nil(uv.fs_stat(base))
        end)
    end)

    describe("delete and quarantine", function()
        it("deletes an existing file and succeeds silently on missing", function()
            local key = "0123456789abcdef"
            local path = Store.path(key)
            write_file(path, "{}")
            local ok, err = Store.delete(key)
            assert.is_true(ok)
            assert.is_nil(err)
            assert.is_nil(uv.fs_stat(path))
            local ok2, err2 = Store.delete(key)
            assert.is_true(ok2)
            assert.is_nil(err2)
            assert.are.equal(0, count_warns())
        end)

        it("does not create the base directory on delete", function()
            Store._reset()
            Store._set_base_dir(root .. "/no_dir")
            local ok, err = Store.delete("0123456789abcdef")
            assert.is_true(ok)
            assert.is_nil(err)
            assert.is_nil(uv.fs_stat(root .. "/no_dir"))
        end)

        it("returns false and warns once on a non-ENOENT delete error", function()
            local key = "0123456789abcdef"
            local path = Store.path(key)
            vim.fn.mkdir(path, "p")
            local ok, err = Store.delete(key)
            assert.is_false(ok)
            assert.is_string(err)
            assert.are.equal(1, count_warns())
            local ok2, err2 = Store.delete(key)
            assert.is_false(ok2)
            assert.is_string(err2)
            assert.are.equal(1, count_warns())
            assert.is_not_nil(uv.fs_stat(path))
        end)

        it("quarantines via the public helper and is safe on missing files", function()
            local key = "fedcba9876543210"
            local path = Store.path(key)
            local body = '{"version":1,"loops":{}}'
            write_file(path, body)
            local ok, err = Store.quarantine(key)
            assert.is_true(ok)
            assert.is_nil(err)
            assert.is_nil(uv.fs_stat(path))
            assert.are.equal(body, read_file(path .. ".corrupt"))
            local ok2, err2 = Store.quarantine(key)
            assert.is_true(ok2)
            assert.is_nil(err2)
            assert.are.equal(0, count_warns())
        end)

        it("returns false and warns once when quarantine rename fails", function()
            local blocker = root .. "/blocker"
            write_file(blocker, "x")
            Store._reset()
            Store._set_base_dir(blocker)
            local key = "0123456789abcdef"
            local ok, err = Store.quarantine(key)
            assert.is_false(ok)
            assert.is_string(err)
            assert.are.equal(1, count_warns())
            local ok2 = Store.quarantine(key)
            assert.is_false(ok2)
            assert.are.equal(1, count_warns())
        end)
    end)

    describe("sweep", function()
        it("removes only old hex .json regular files, in bounded batches", function()
            local now_sec = os.time()
            local old = now_sec - 40 * 86400
            local old_a = make_file(base, "0123456789abcdef.json", "{}", old)
            local old_b = make_file(base, "fedcba9876543210.json", "{}", old)
            local fresh = make_file(base, "1111111111111111.json", "{}", now_sec)
            local freshish = make_file(base, "5555555555555555.json", "{}", now_sec - 29 * 86400)
            local notes = make_file(base, "notes.txt", "{}", old)
            local corrupt = make_file(base, "2222222222222222.json.corrupt", "{}", old)
            local temp = make_file(base, "3333333333333333.json.tmp.123", "{}", old)
            local uppercase = make_file(base, "ABCDEF0123456789.json", "{}", old)
            local nonhex = make_file(base, "zzzz.json", "{}", old)
            local dir_path = base .. "/4444444444444444.json"
            assert(uv.fs_mkdir(dir_path, 493))
            set_mtime(dir_path, old)

            local total_scanned, total_removed, calls, saw_done = 0, 0, 0, false
            local guard = 0
            while guard < 100 do
                guard = guard + 1
                local res = Store.sweep_once(2)
                calls = calls + 1
                assert.is_true(res.scanned <= 2)
                total_scanned = total_scanned + res.scanned
                total_removed = total_removed + res.removed
                if res.done then
                    saw_done = true
                    break
                end
            end
            assert.is_true(saw_done)
            assert.is_true(calls > 1)
            assert.are.equal(2, total_removed)
            assert.are.equal(10, total_scanned)
            assert.is_nil(uv.fs_stat(old_a))
            assert.is_nil(uv.fs_stat(old_b))
            assert.is_not_nil(uv.fs_stat(fresh))
            assert.is_not_nil(uv.fs_stat(freshish))
            assert.is_not_nil(uv.fs_stat(notes))
            assert.is_not_nil(uv.fs_stat(corrupt))
            assert.is_not_nil(uv.fs_stat(temp))
            assert.is_not_nil(uv.fs_stat(uppercase))
            assert.is_not_nil(uv.fs_stat(nonhex))
            assert.is_true(is_dir(dir_path))
            assert.are.equal(0, count_warns())
        end)

        it("closes the directory handle on _reset and resumes cleanly", function()
            local old = os.time() - 40 * 86400
            local files = {}
            for index = 1, 3 do
                local key = string.format("%016x", index)
                files[#files + 1] = make_file(base, key .. ".json", "{}", old)
            end
            local first = Store.sweep_once(1)
            assert.are.equal(1, first.scanned)
            assert.are.equal(1, first.removed)
            assert.is_false(first.done)

            local counts, total = with_io_count(function()
                Store._reset()
            end)
            assert.is_true(total >= 1)
            assert.are.equal(1, counts.fs_closedir or 0)
            assert.are.equal(0, counts.fs_rename or 0)
            assert.are.equal(0, counts.fs_unlink or 0)

            Store._set_base_dir(base)
            local removed = 0
            local guard = 0
            while guard < 20 do
                guard = guard + 1
                local res = Store.sweep_once(10)
                removed = removed + res.removed
                if res.done then
                    break
                end
            end
            assert.are.equal(2, removed)
            for _, path in ipairs(files) do
                assert.is_nil(uv.fs_stat(path))
            end
        end)

        it("is a no-op when the base directory is missing", function()
            local missing = root .. "/no_such_dir"
            Store._reset()
            Store._set_base_dir(missing)
            local res = Store.sweep_once()
            assert.are.same({ scanned = 0, removed = 0, done = true }, res)
            assert.is_nil(uv.fs_stat(missing))
            assert.are.equal(0, count_warns())
        end)

        it("warns once and returns done on sweep errors", function()
            local not_dir = root .. "/not_a_dir"
            write_file(not_dir, "x")
            Store._reset()
            Store._set_base_dir(not_dir)
            local first = Store.sweep_once()
            local second = Store.sweep_once()
            assert.are.same({ scanned = 0, removed = 0, done = true }, first)
            assert.are.same({ scanned = 0, removed = 0, done = true }, second)
            assert.are.equal(1, count_warns())
        end)

        it("no-ops when the libuv directory API is unavailable", function()
            local saved_opendir = uv.fs_opendir
            local saved_readdir = uv.fs_readdir
            local saved_closedir = uv.fs_closedir
            uv.fs_opendir = nil
            uv.fs_readdir = nil
            uv.fs_closedir = nil
            local ok, res = pcall(Store.sweep_once)
            uv.fs_opendir = saved_opendir
            uv.fs_readdir = saved_readdir
            uv.fs_closedir = saved_closedir
            assert.is_true(ok)
            assert.are.same({ scanned = 0, removed = 0, done = true }, res)
        end)

        it("does not schedule timers, require config/notify or touch disk at load", function()
            local saved_store_mod = package.loaded["pi.loop_store"]
            local saved_config_mod = package.loaded["pi.config"]
            local saved_notify_mod = package.loaded["pi.notify"]
            local saved_defer = vim.defer_fn
            local defer_calls = 0
            vim.defer_fn = function()
                defer_calls = defer_calls + 1
                return { stop = function() end, close = function() end }
            end
            package.loaded["pi.loop_store"] = nil
            package.loaded["pi.config"] = nil
            package.loaded["pi.notify"] = nil
            local loaded_ok, fresh
            local counts, total = with_io_count(function()
                loaded_ok, fresh = pcall(require, "pi.loop_store")
            end)
            local config_loaded = package.loaded["pi.config"] ~= nil
            local notify_loaded = package.loaded["pi.notify"] ~= nil
            package.loaded["pi.loop_store"] = saved_store_mod
            package.loaded["pi.config"] = saved_config_mod
            package.loaded["pi.notify"] = saved_notify_mod
            vim.defer_fn = saved_defer
            assert.is_true(loaded_ok)
            assert.is_table(fresh)
            assert.is_true(fresh.VERSION == 1)
            assert.are.equal(0, defer_calls)
            assert.is_false(config_loaded)
            assert.is_false(notify_loaded)
            assert.are.equal(0, total)
            assert.are.equal(0, counts.fs_open or 0)
        end)

        it("schedules repeated sweep ticks guarded by generation", function()
            local saved_defer = vim.defer_fn
            local scheduled = {}
            vim.defer_fn = function(cb, ms)
                scheduled[#scheduled + 1] = { cb = cb, ms = ms }
                return { stop = function() end, close = function() end }
            end
            local old = os.time() - 40 * 86400
            local key = "0123456789abcdef"
            local old_path = make_file(base, key .. ".json", "{}", old)
            Store.schedule_sweep()
            local scheduled_count = #scheduled
            local delay = scheduled[1] and scheduled[1].ms
            local cb = scheduled[1] and scheduled[1].cb
            Store.schedule_sweep()
            local count_after_second = #scheduled
            local ok_tick = pcall(cb)
            local file_gone = uv.fs_stat(old_path) == nil
            local count_after_tick = #scheduled

            Store._reset()
            Store._set_base_dir(base)
            Store.schedule_sweep()
            local stale_cb = scheduled[#scheduled] and scheduled[#scheduled].cb
            local count_before_stale = #scheduled
            Store._reset()
            local stale_result = {
                pcall(function()
                    return with_io_count(function()
                        stale_cb()
                    end)
                end),
            }
            local count_after_stale = #scheduled

            Config.options.loop.persist = false
            Store.schedule_sweep()
            local count_disabled = #scheduled
            vim.defer_fn = saved_defer

            assert.is_true(ok_tick)
            assert.are.equal(1, scheduled_count)
            assert.is_true(type(delay) == "number" and delay > 0)
            assert.are.equal(1, count_after_second)
            assert.is_true(file_gone)
            assert.are.equal(1, count_after_tick)
            assert.is_true(stale_result[1])
            assert.is_table(stale_result[2])
            assert.are.equal(0, stale_result[3])
            assert.is_true(count_before_stale >= 2)
            assert.are.equal(count_before_stale, count_after_stale)
            assert.are.equal(count_after_stale, count_disabled)
        end)
    end)

    describe("_reset", function()
        it("clears override without deleting files", function()
            local key = "0123456789abcdef"
            local path = Store.path(key)
            write_file(path, "{}")
            local marker = base .. "/keep.txt"
            write_file(marker, "keep")
            Store._set_base_dir(root .. "/other")
            Store._reset()
            Config.options.loop.persist_dir = root .. "/configured/"
            assert.are.equal(root .. "/configured", Store.base_dir())
            assert.is_not_nil(uv.fs_stat(marker))
            assert.is_not_nil(uv.fs_stat(path))
            Config.options.loop.persist_dir = nil
            Store._set_base_dir(nil)
            assert.is_truthy(Store.base_dir():match("/pi/loops$"))
            assert.is_true(exists(path))
        end)
    end)
end)
