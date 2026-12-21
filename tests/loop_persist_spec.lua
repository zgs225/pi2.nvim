-- Persistence tests for pi.loop <-> pi.loop_store integration.
-- Hermetic: temp base dir via LoopStore._set_base_dir, injected mono+wall
-- clocks, temp cwd/agent dir; never touches stdpath data or ~/.pi.

local Loop = require("pi.loop")
local LoopPrompt = require("pi.loop_prompt")
local Store = require("pi.loop_store")
local Config = require("pi.config")

local uv = vim.uv or vim.loop

local MIN_MS = 60000
local DAY_MS = 86400000
local MAX_TTL_MS = 30 * DAY_MS
local WALL0 = 1700000000000
local MONO0 = 5000000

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

local now = MONO0
local wall = WALL0
local test_root
local test_cwd
local base_dir
local saved_loop_cfg
local saved_agent_dir
local saved_env_agent_dir
local original_notify = package.loaded["pi.notify"]
local original_loops_ui = package.loaded["pi.ui.loops"]
local notify_log = {}
local panel_events = {}

local function install_stubs()
    notify_log = {}
    panel_events = {}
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
    package.loaded["pi.ui.loops"] = {
        on_loop_change = function(session, opts)
            panel_events[#panel_events + 1] = { session = session, opts = opts }
        end,
    }
end

local function restore_stubs()
    package.loaded["pi.notify"] = original_notify
    package.loaded["pi.ui.loops"] = original_loops_ui
end

local function has_notification(fragment, kind)
    for _, entry in ipairs(notify_log) do
        if (not kind or entry.kind == kind) and entry.message:find(fragment, 1, true) then
            return true
        end
    end
    return false
end

local function count_notifications(fragment, kind)
    local count = 0
    for _, entry in ipairs(notify_log) do
        if (not kind or entry.kind == kind) and entry.message:find(fragment, 1, true) then
            count = count + 1
        end
    end
    return count
end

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
---@return boolean
local function file_exists(path)
    return uv.fs_stat(path) ~= nil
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

--- Count filesystem calls and deferred scheduling made by `fn`.
---@param fn fun(): any
---@return any result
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
    local original_defer = vim.defer_fn
    counts.defer = 0
    vim.defer_fn = function(...)
        counts.defer = counts.defer + 1
        return original_defer(...)
    end
    local results = { pcall(fn) }
    for _, name in ipairs(IO_FUNCS) do
        uv[name] = originals[name]
    end
    vim.defer_fn = original_defer
    if not results[1] then
        error(results[2], 0)
    end
    local total = 0
    for _, count in pairs(counts) do
        total = total + count
    end
    return results[2], counts, total
end

---@param opts table
---@param key string
---@param default any
---@return any
local function field_or_default(opts, key, default)
    if opts[key] ~= nil then
        if opts[key] == false then
            return nil
        end
        return opts[key]
    end
    return default
end

local function make_session(opts)
    opts = opts or {}
    local session = {
        id = field_or_default(opts, "id", "sess-persist-1"),
        cwd = field_or_default(opts, "cwd", test_cwd),
        session_file = field_or_default(
            opts,
            "session_file",
            test_root .. "/sessions/" .. (opts.file_name or "session-1.jsonl")
        ),
        _detached_busy = opts.busy == true,
        rpc_running = opts.rpc_running ~= false,
        streaming = false,
        compacting = false,
        retrying = false,
        submissions = {},
        summaries = {},
        summary_calls = 0,
        last_summary = nil,
    }
    session.rpc = {
        is_running = function()
            return session.rpc_running
        end,
    }
    session.chat = {
        is_streaming = function()
            return session.streaming
        end,
        is_compacting = function()
            return session.compacting
        end,
        is_retrying = function()
            return session.retrying
        end,
        set_loop_summary = function(_, summary)
            session.summary_calls = session.summary_calls + 1
            session.last_summary = summary
            if summary ~= nil then
                session.summaries[#session.summaries + 1] = summary
            end
        end,
        submit_loop_prompt = function(_, text, meta, cb)
            session.submissions[#session.submissions + 1] = {
                text = text,
                meta = meta,
                cb = cb,
            }
            return true
        end,
    }
    return session
end

local function start_loop(session, overrides)
    local opts = vim.tbl_extend("force", { prompt = "check deploy", interval = "5m" }, overrides or {})
    local loop, err = Loop.start(session, opts)
    assert.is_nil(err)
    assert.is_not_nil(loop)
    return loop
end

local function respond(submission, res)
    assert.is_function(submission.cb)
    submission.cb(res or { success = true, data = { disposition = "started" } })
end

local function settle(session, info)
    Loop.on_session_settled(session, info or { aborted = false, error = false })
end

local function advance_window(ms)
    now = now + ms
    wall = wall + ms
end

local function key_of(session)
    return Store.key_for_session(session)
end

local function path_of(key)
    return Store.path(key)
end

local function record_at(path)
    local body = read_file(path)
    assert.is_not_nil(body, "expected record file at " .. tostring(path))
    local ok, decoded = pcall(vim.json.decode, body)
    assert.is_true(ok)
    assert.is_table(decoded)
    return decoded
end

local function empty_record()
    return {
        version = 1,
        saved_at = wall,
        loops = {},
    }
end

local function make_item(id, overrides)
    local item = {
        id = id,
        prompt = "check deploy",
        prompt_source = "literal",
        interval_ms = 300000,
        created_at = wall - 10000,
        expires_at = wall + DAY_MS,
        iterations = 1,
        state = "waiting",
        next_due_at = wall + 60000,
    }
    for key, value in pairs(overrides or {}) do
        item[key] = value
    end
    return item
end

local function make_record(loops, overrides)
    local record = {
        version = 1,
        saved_at = wall,
        session_file = test_root .. "/sessions/session-1.jsonl",
        session_id = "sess-persist-1",
        cwd = test_cwd,
        loops = loops,
    }
    for key, value in pairs(overrides or {}) do
        record[key] = value
    end
    return record
end

describe("pi.loop persistence", function()
    before_each(function()
        now = MONO0
        wall = WALL0
        Loop._reset()
        saved_loop_cfg = vim.deepcopy(Config.options.loop)
        saved_agent_dir = Config.options.agent_dir
        saved_env_agent_dir = vim.env.PI_CODING_AGENT_DIR
        Config.options.loop.persist = true
        Config.options.loop.persist_dir = nil
        Config.options.agent_dir = nil
        vim.env.PI_CODING_AGENT_DIR = nil
        install_stubs()
        local root_path = vim.fn.tempname()
        vim.fn.mkdir(root_path, "p")
        test_root = uv.fs_realpath(root_path) or root_path
        test_cwd = test_root .. "/project"
        base_dir = test_root .. "/loops"
        local agent_dir = test_root .. "/agent"
        vim.fn.mkdir(test_cwd, "p")
        vim.fn.mkdir(agent_dir, "p")
        vim.fn.mkdir(base_dir, "p")
        LoopPrompt._set_agent_dir(agent_dir)
        Config.options.agent_dir = agent_dir
        Store._set_base_dir(base_dir)
        Loop._set_clock(function()
            return now
        end)
        Loop._set_wall_clock(function()
            return wall
        end)
    end)

    after_each(function()
        Loop._reset()
        Loop._set_clock(nil)
        Loop._set_wall_clock(nil)
        restore_stubs()
        Config.options.loop = saved_loop_cfg
        Config.options.agent_dir = saved_agent_dir
        vim.env.PI_CODING_AGENT_DIR = saved_env_agent_dir
        if test_root then
            pcall(vim.fn.delete, test_root, "rf")
        end
        test_root = nil
        test_cwd = nil
        base_dir = nil
    end)

    describe("save on commit", function()
        it("saves the full record on start, settle, pause, resume, run and stop", function()
            local session = make_session()
            local key = key_of(session)
            assert.is_not_nil(key)
            local loop = start_loop(session)

            local record = record_at(path_of(key))
            assert.are.equal(1, record.version)
            assert.are.equal(wall, record.saved_at)
            assert.are.equal(session.session_file, record.session_file)
            assert.are.equal("sess-persist-1", record.session_id)
            assert.are.equal(test_cwd, record.cwd)
            local item = record.loops[loop.id]
            assert.is_table(item)
            assert.are.equal(loop.id, item.id)
            assert.are.equal("check deploy", item.prompt)
            assert.are.equal("literal", item.prompt_source)
            assert.are.equal(300000, item.interval_ms)
            assert.are.equal(WALL0, item.created_at)
            assert.are.equal(WALL0 + MAX_TTL_MS, item.expires_at)
            assert.are.equal(1, item.iterations)
            assert.are.equal("waiting", item.state)
            assert.are.equal(WALL0, item.next_due_at)
            assert.are.equal(WALL0, item.last_started_at)
            assert.are.equal(0, item.consecutive_failures)
            assert.is_nil(item.max_iterations)
            assert.is_nil(item.until_marker)
            assert.is_nil(item.paused_reason)
            assert.is_nil(item.last_settled_at)
            assert.is_nil(item._seq)
            assert.is_nil(item.pending_extra)
            assert.is_nil(item.pending_extra_at)
            assert.is_nil(item.prompt_path)
            assert.is_nil(item.prompt_truncated)

            advance_window(120000)
            respond(session.submissions[1])
            settle(session)
            record = record_at(path_of(key))
            item = record.loops[loop.id]
            assert.are.equal("waiting", item.state)
            assert.are.equal(WALL0 + 420000, item.next_due_at)
            assert.are.equal(WALL0 + 120000, item.last_settled_at)

            assert(Loop.pause(session, loop.id))
            record = record_at(path_of(key))
            item = record.loops[loop.id]
            assert.are.equal("paused", item.state)
            assert.is_nil(item.next_due_at)
            assert.are.equal("paused by user", item.paused_reason)

            assert(Loop.resume(session, loop.id))
            record = record_at(path_of(key))
            item = record.loops[loop.id]
            assert.are.equal("waiting", item.state)
            assert.are.equal(WALL0 + 120000, item.next_due_at)
            assert.are.equal(2, item.iterations)
            assert.are.equal(WALL0 + 120000, item.last_started_at)
            assert.is_nil(item.paused_reason)
            assert.are.equal(2, #session.submissions)

            respond(session.submissions[2])
            settle(session)
            advance_window(1000)
            assert(Loop.run_now(session, loop.id))
            record = record_at(path_of(key))
            item = record.loops[loop.id]
            assert.are.equal("waiting", item.state)
            assert.are.equal(WALL0 + 420000, item.next_due_at)
            assert.are.equal(3, item.iterations)
            assert.are.equal(WALL0 + 121000, item.last_started_at)

            respond(session.submissions[3])
            settle(session)
            assert(Loop.stop(session, loop.id))
            assert.is_false(file_exists(path_of(key)))
            assert.is_false(Loop.has_state(session))
            assert.are.equal(0, #Loop.list(session))
        end)

        it("keeps other loops in the record when one is stopped", function()
            local session = make_session()
            local key = key_of(session)
            local first = start_loop(session, { prompt = "first" })
            local second = start_loop(session, { prompt = "second" })
            assert(Loop.stop(session, second.id))
            local record = record_at(path_of(key))
            assert.is_not_nil(record.loops[first.id])
            assert.is_nil(record.loops[second.id])
        end)

        it("deletes the record when the last loop stops while its run is still active", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            assert.is_true(file_exists(path_of(key)))
            local cb = session.submissions[1].cb

            assert(Loop.stop(session, loop.id))
            assert.is_false(file_exists(path_of(key)))
            assert.is_true(Loop.has_state(session), "active run keeps the in-memory state alive briefly")
            assert.are.equal(0, #Loop.list(session))

            cb({ success = true, data = { disposition = "started" } })
            settle(session)
            assert.is_false(Loop.has_state(session))
            assert.is_false(file_exists(path_of(key)))
        end)

        it("folds pending_extra into next_due_at on save and excludes transient fields", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            respond(session.submissions[1])
            settle(session)
            local waiting = assert(Loop.status(session, loop.id))
            assert.are.equal(now + 300000, waiting.next_due_at)

            advance_window(10000)
            session.streaming = true
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(1, #session.submissions, "busy session queues the extra round")
            local record = record_at(path_of(key))
            local item = record.loops[loop.id]
            assert.are.equal("waiting", item.state)
            assert.are.equal(wall, item.next_due_at)
            assert.are.equal(1, item.iterations)
            assert.is_nil(item.pending_extra)
            assert.is_nil(item.pending_extra_at)
            assert.is_nil(item._seq)
        end)

        it("warns once and keeps loops running when persistence writes fail", function()
            local blocker = test_root .. "/blocker"
            local fd = assert(uv.fs_open(blocker, "w", 420))
            assert(uv.fs_close(fd))
            Store._set_base_dir(blocker .. "/loops")

            local session = make_session()
            local loop = start_loop(session)
            assert.are.equal("running", Loop.status(session, loop.id).state)
            respond(session.submissions[1])
            settle(session)
            assert.are.equal("waiting", Loop.status(session, loop.id).state)
            assert(Loop.pause(session, loop.id))
            assert.are.equal("paused", Loop.status(session, loop.id).state)
            assert.are.equal(1, count_notifications("pi.loop_store", "warn"))
            assert.is_false(has_notification("persistence save failed", "warn"))
        end)

        it("catches unexpected save exceptions and warns once without pausing", function()
            local session = make_session()
            local real_write = Store.write
            Store.write = function()
                error("write exploded")
            end
            local ok, loop_or_err = pcall(function()
                return start_loop(session)
            end)
            Store.write = real_write
            assert.is_true(ok)
            local loop = loop_or_err
            assert.are.equal("running", Loop.status(session, loop.id).state)
            assert.are.equal(1, count_notifications("persistence save failed", "warn"))
            respond(session.submissions[1])
            settle(session)
            assert.are.equal("waiting", Loop.status(session, loop.id).state)
            assert.are.equal(1, count_notifications("persistence save failed", "warn"))
        end)

        it("migrates from the fallback key to the file key on save", function()
            local session = make_session({ session_file = false })
            local fallback = Store.fallback_key(session.id, session.cwd)
            assert.is_not_nil(fallback)
            assert.is_nil(Store.file_key(session.session_file))
            assert.are.equal(fallback, key_of(session))

            local loop = start_loop(session)
            assert.is_true(file_exists(path_of(fallback)))
            assert.are.equal(loop.id, record_at(path_of(fallback)).loops[loop.id].id)

            session.session_file = test_root .. "/sessions/migrated.jsonl"
            local file_key = Store.file_key(session.session_file)
            assert.is_not_nil(file_key)
            assert.are_not.equal(fallback, file_key)

            respond(session.submissions[1])
            settle(session)
            assert.is_true(file_exists(path_of(file_key)))
            assert.is_false(file_exists(path_of(fallback)))
            assert.is_not_nil(record_at(path_of(file_key)).loops[loop.id])
        end)

        it("keeps the old owner record when a migration write fails and retries later", function()
            local session = make_session({ session_file = false })
            local fallback = Store.fallback_key(session.id, session.cwd)
            local loop = start_loop(session)
            assert.is_true(file_exists(path_of(fallback)))

            session.session_file = test_root .. "/sessions/migrate-retry.jsonl"
            local file_key = Store.file_key(session.session_file)
            local real_write = Store.write
            Store.write = function()
                return false, "simulated failure"
            end
            local ok = pcall(function()
                assert(Loop.pause(session, loop.id))
            end)
            Store.write = real_write
            assert.is_true(ok)
            assert.is_true(file_exists(path_of(fallback)))
            assert.is_false(file_exists(path_of(file_key)))
            assert.are.equal("paused", Loop.status(session, loop.id).state)

            assert(Loop.resume(session, loop.id))
            assert.is_false(file_exists(path_of(fallback)))
            assert.is_true(file_exists(path_of(file_key)))
            local item = record_at(path_of(file_key)).loops[loop.id]
            assert.is_not_nil(item)
        end)

        it("deletes both file and fallback keys when the record is discarded on empty stop", function()
            local session = make_session()
            local keys = Store.keys_for_session(session)
            assert.is_not_nil(keys.file)
            assert.is_not_nil(keys.fallback)
            Store.write(keys.fallback, empty_record())
            local loop = start_loop(session)
            assert.is_true(file_exists(path_of(keys.file)))

            assert(Loop.stop(session, loop.id))
            assert.is_false(file_exists(path_of(keys.file)))
            assert.is_false(file_exists(path_of(keys.fallback)))
        end)
    end)

    describe("suspend and discard", function()
        it("suspend flushes even when clean, keeps the file, clears memory and is idempotent", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            respond(session.submissions[1])
            settle(session)
            local before = record_at(path_of(key))
            assert.are.equal(WALL0, before.saved_at)

            wall = WALL0 + 5000
            local calls_before = session.summary_calls
            Loop.suspend(session)
            local record = record_at(path_of(key))
            assert.are.equal(wall, record.saved_at)
            assert.are.equal(loop.id, record.loops[loop.id].id)
            assert.are.equal(wall + 300000, record.loops[loop.id].next_due_at)
            assert.is_false(Loop.has_state(session))
            assert.are.equal(0, #Loop.list(session))
            assert.is_nil(Loop.summary(session))
            assert.is_true(session.summary_calls > calls_before)
            assert.is_nil(session.last_summary)

            local _, _, total = with_io_count(function()
                Loop.suspend(session)
            end)
            assert.are.equal(0, total)
            assert.are.equal(wall, record_at(path_of(key)).saved_at)
        end)

        it("suspend of a running loop saves waiting with due now and clears state", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            assert.are.equal(1, #session.submissions)
            Loop.suspend(session)
            local item = record_at(path_of(key)).loops[loop.id]
            assert.are.equal("waiting", item.state)
            assert.are.equal(WALL0, item.next_due_at)
            assert.is_false(Loop.has_state(session))
            assert.are.equal(1, #session.submissions)
        end)

        it("suspend deletes persisted keys when the state has no loops left", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            assert(Loop.stop(session, loop.id))
            assert.is_false(file_exists(path_of(key)))
            assert.is_true(Loop.has_state(session))
            Loop.suspend(session)
            assert.is_false(Loop.has_state(session))
            assert.is_false(file_exists(path_of(key)))
        end)

        it("suspend and discard with no state are no-ops without I/O", function()
            local session = make_session()
            local key = key_of(session)
            Store.write(key, empty_record())
            local _, _, total_suspend = with_io_count(function()
                Loop.suspend(session)
            end)
            assert.are.equal(0, total_suspend)
            local _, discard_counts, total_discard = with_io_count(function()
                Loop.discard(session)
            end)
            assert.is_true(total_discard > 0)
            assert.are.equal(2, discard_counts.fs_unlink)
            assert.are.equal(1, discard_counts.defer)
            assert.is_false(file_exists(path_of(key)))
        end)

        it("discard clears memory, deletes the record and syncs UI", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            respond(session.submissions[1])
            settle(session)
            assert.is_true(file_exists(path_of(key)))
            local calls_before = session.summary_calls

            Loop.discard(session)
            assert.is_false(Loop.has_state(session))
            assert.are.equal(0, #Loop.list(session))
            assert.is_false(file_exists(path_of(key)))
            assert.is_true(session.summary_calls > calls_before)
            assert.is_nil(session.last_summary)
            assert.is_nil(Loop.status(session, loop.id))
        end)

        it("discard works without in-memory state and deletes old_keys (string and array)", function()
            local session = make_session()
            local keys = Store.keys_for_session(session)
            local old_file = Store.file_key(test_root .. "/sessions/old.jsonl")
            local old_extra = Store.file_key(test_root .. "/sessions/extra.jsonl")
            for _, key in ipairs({ keys.file, keys.fallback, old_file, old_extra }) do
                Store.write(key, empty_record())
                assert.is_true(file_exists(path_of(key)))
            end
            local calls_before = session.summary_calls

            Loop.discard(session, { old_file, old_extra })
            assert.is_false(file_exists(path_of(keys.file)))
            assert.is_false(file_exists(path_of(keys.fallback)))
            assert.is_false(file_exists(path_of(old_file)))
            assert.is_false(file_exists(path_of(old_extra)))
            assert.is_false(Loop.has_state(session))
            assert.is_true(session.summary_calls > calls_before)

            local session2 = make_session({ file_name = "second.jsonl" })
            local old_single = Store.file_key(test_root .. "/sessions/single.jsonl")
            Store.write(old_single, empty_record())
            Loop.discard(session2, old_single)
            assert.is_false(file_exists(path_of(old_single)))
        end)

        it("discard obeys persist=false with zero I/O and keeps an existing file", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            respond(session.submissions[1])
            settle(session)
            assert.is_true(file_exists(path_of(key)))

            Config.options.loop.persist = false
            local _, counts, total = with_io_count(function()
                Loop.discard(session)
            end)
            assert.are.equal(0, total)
            assert.are.equal(0, counts.fs_unlink or 0)
            assert.is_false(Loop.has_state(session))
            assert.is_true(file_exists(path_of(key)))
            assert.is_not_nil(loop.id)
        end)

        it("clear_session remains a discard-compatible wrapper", function()
            local session = make_session()
            local key = key_of(session)
            local loop = start_loop(session)
            respond(session.submissions[1])
            settle(session)
            assert.is_true(file_exists(path_of(key)))

            Loop.clear_session(session)
            assert.is_false(file_exists(path_of(key)))
            assert.is_false(Loop.has_state(session))
            assert.are.equal(0, #Loop.list(session))
            assert.is_nil(Loop.status(session, loop.id))
        end)
    end)

    describe("restore", function()
        it("validates/normalizes loops and schedules idle processing asynchronously", function()
            local session = make_session()
            local key = key_of(session)
            local record = make_record({
                ["abc00001"] = make_item("abc00001", {
                    prompt = "run me",
                    prompt_source = "literal",
                    interval_ms = 120000,
                    created_at = WALL0 - 10000,
                    expires_at = WALL0 + 2 * DAY_MS,
                    iterations = 2,
                    max_iterations = 5,
                    state = "running",
                    next_due_at = WALL0 - 5000,
                    last_started_at = WALL0 - 5000,
                    last_settled_at = WALL0 - 2000,
                    consecutive_failures = 1,
                    until_marker = "DONE",
                    paused_reason = "stale",
                }),
                ["abc00002"] = make_item("abc00002", {
                    prompt = "project prompt",
                    prompt_source = "project",
                    prompt_path = test_root .. "/project/.pi/loop.md",
                    prompt_truncated = true,
                    interval_ms = 30000,
                    created_at = WALL0 - 1000,
                    expires_at = WALL0 + DAY_MS,
                    iterations = 3,
                    state = "paused",
                    paused_reason = "aborted by user",
                    next_due_at = WALL0 + 999999,
                }),
                ["abc00003"] = make_item("abc00003", {
                    prompt = "later",
                    interval_ms = 300000,
                    created_at = WALL0,
                    expires_at = WALL0 + 2 * DAY_MS,
                    iterations = 0,
                    state = "waiting",
                    next_due_at = WALL0 + 120000,
                }),
                ["abc00004"] = make_item("abc00004", {
                    prompt = "due now",
                    interval_ms = 300000,
                    created_at = WALL0,
                    expires_at = WALL0 + 2 * DAY_MS,
                    iterations = 0,
                    state = "waiting",
                    next_due_at = "bad",
                }),
            })
            local restored, dropped, err = Loop.restore(session, record, key)
            assert.is_nil(err)
            assert.are.equal(4, restored)
            assert.are.equal(0, dropped)
            assert.is_true(Loop.has_state(session))
            assert.are.equal(0, #session.submissions, "restore must not process synchronously")

            local first = assert(Loop.status(session, "abc00001"))
            assert.are.equal("waiting", first.state)
            assert.are.equal("run me", first.prompt)
            assert.are.equal(2, first.iterations)
            assert.are.equal(5, first.max_iterations)
            assert.are.equal(1, first.consecutive_failures)
            assert.are.equal("DONE", first.until_marker)
            assert.are.equal("literal", first.prompt_source)
            assert.is_nil(first.prompt_path)
            assert.is_nil(first.prompt_truncated)
            assert.is_nil(first.paused_reason)
            assert.are.equal(MONO0, first.next_due_at)
            assert.are.equal(MONO0 - 5000, first.last_started_at)
            assert.are.equal(MONO0 - 2000, first.last_settled_at)
            assert.are.equal(MONO0 - 10000, first.created_at)

            local second = assert(Loop.status(session, "abc00002"))
            assert.are.equal("paused", second.state)
            assert.are.equal("aborted by user", second.paused_reason)
            assert.is_nil(second.next_due_at)
            assert.are.equal(MIN_MS, second.interval_ms)
            assert.are.equal(0, second.consecutive_failures)
            assert.are.equal("project", second.prompt_source)
            assert.are.equal(test_root .. "/project/.pi/loop.md", second.prompt_path)
            assert.is_true(second.prompt_truncated)
            assert.are.equal("project prompt", second.prompt)

            local third = assert(Loop.status(session, "abc00003"))
            assert.are.equal("waiting", third.state)
            assert.are.equal(MONO0 + 120000, third.next_due_at)
            assert.are.equal(MONO0, third.created_at)

            local fourth = assert(Loop.status(session, "abc00004"))
            assert.are.equal("waiting", fourth.state)
            assert.are.equal(MONO0, fourth.next_due_at)

            local saw_no_auto_open = false
            for _, event in ipairs(panel_events) do
                if event.session == session and type(event.opts) == "table" and event.opts.no_auto_open == true then
                    saw_no_auto_open = true
                end
            end
            assert.is_true(saw_no_auto_open)
            assert.is_true(has_notification("Restored 4 loop(s)", "info"))
            assert.is_false(has_notification("dropped", "info"))

            assert.is_true(vim.wait(1000, function()
                return #session.submissions >= 1
            end, 5))
            assert.are.equal(1, #session.submissions)
            assert.are.equal("run me", session.submissions[1].text)
            assert.are.equal("abc00001", session.submissions[1].meta.loop_id)
            assert.are.equal(3, session.submissions[1].meta.iteration)

            respond(session.submissions[1])
            settle(session)
            assert.are.equal(2, #session.submissions)
            assert.are.equal("due now", session.submissions[2].text)
            assert.are.equal("abc00004", session.submissions[2].meta.loop_id)
            assert.are.equal(1, session.submissions[2].meta.iteration)
        end)

        it("drops invalid, expired and maxed entries individually", function()
            local session = make_session()
            local cases = {
                {
                    label = "expired",
                    item = make_item("deadbeef", { expires_at = wall - 1, created_at = wall - 10000 }),
                },
                {
                    label = "expired exactly now",
                    item = make_item("deadbeef", { expires_at = wall, created_at = wall - 10000 }),
                },
                {
                    label = "max reached",
                    item = make_item("deadbeef", { max_iterations = 2, iterations = 2 }),
                },
                { label = "max zero", item = make_item("deadbeef", { max_iterations = 0 }) },
                { label = "max fractional", item = make_item("deadbeef", { max_iterations = 2.5 }) },
                { label = "prompt empty", item = make_item("deadbeef", { prompt = "   " }) },
                { label = "prompt local command", item = make_item("deadbeef", { prompt = "/new nope" }) },
                { label = "interval zero", item = make_item("deadbeef", { interval_ms = 0 }) },
                { label = "interval negative", item = make_item("deadbeef", { interval_ms = -1000 }) },
                { label = "interval string", item = make_item("deadbeef", { interval_ms = "5m" }) },
                { label = "interval infinite", item = make_item("deadbeef", { interval_ms = math.huge }) },
                {
                    label = "ttl too long",
                    item = make_item("deadbeef", {
                        created_at = wall,
                        expires_at = wall + MAX_TTL_MS + 1,
                    }),
                },
                { label = "ttl zero", item = make_item("deadbeef", { created_at = wall, expires_at = wall }) },
                { label = "ttl negative", item = make_item("deadbeef", { created_at = wall, expires_at = wall - 1 }) },
                { label = "state invalid", item = make_item("deadbeef", { state = "active" }) },
                { label = "iterations negative", item = make_item("deadbeef", { iterations = -1 }) },
                { label = "iterations fractional", item = make_item("deadbeef", { iterations = 1.5 }) },
                { label = "consecutive negative", item = make_item("deadbeef", { consecutive_failures = -1 }) },
                {
                    label = "consecutive fractional",
                    item = make_item("deadbeef", {
                        consecutive_failures = 1.5,
                    }),
                },
                { label = "until marker empty", item = make_item("deadbeef", { until_marker = "" }) },
                { label = "until marker blank", item = make_item("deadbeef", { until_marker = "   " }) },
                { label = "until marker non-string", item = make_item("deadbeef", { until_marker = 42 }) },
                { label = "prompt_path non-string", item = make_item("deadbeef", { prompt_path = 42 }) },
                { label = "created_at non-number", item = make_item("deadbeef", { created_at = "yesterday" }) },
                { label = "expires_at NaN", item = make_item("deadbeef", { expires_at = 0 / 0 }) },
                { label = "id mismatch", loops = { ["deadbeef"] = make_item("feedface") } },
                { label = "id uppercase", loops = { ["DEADBEEF"] = make_item("DEADBEEF") } },
                { label = "id short", loops = { ["abc"] = make_item("abc") } },
            }
            local missing_prompt = make_item("deadbeef")
            missing_prompt.prompt = nil
            cases[#cases + 1] = { label = "prompt missing", item = missing_prompt }
            local missing_iterations = make_item("deadbeef")
            missing_iterations.iterations = nil
            cases[#cases + 1] = { label = "iterations missing", item = missing_iterations }

            for _, case in ipairs(cases) do
                local loops = case.loops or { ["deadbeef"] = case.item }
                local restored, dropped, err = Loop.restore(session, make_record(loops), nil)
                assert.is_nil(err, case.label)
                assert.are.equal(0, restored, case.label)
                assert.are.equal(1, dropped, case.label)
                assert.is_false(Loop.has_state(session), case.label)
            end
        end)

        it("clamps TTL on backward wall drift and drops expired/maxed entries with one notification", function()
            local session = make_session()
            local record = make_record({
                ["aaaa0001"] = make_item("aaaa0001", {
                    created_at = WALL0,
                    expires_at = WALL0 + MAX_TTL_MS,
                    next_due_at = WALL0 + 600000,
                }),
                ["bbbb0001"] = make_item("bbbb0001", {
                    created_at = WALL0 - 12 * DAY_MS,
                    expires_at = WALL0 - 10 * DAY_MS,
                }),
                ["cccc0001"] = make_item("cccc0001", { max_iterations = 1, iterations = 1 }),
            })
            wall = WALL0 - 10 * DAY_MS
            local restored, dropped, err = Loop.restore(session, record, nil)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(2, dropped)
            local kept = assert(Loop.status(session, "aaaa0001"))
            assert.are.equal(now + MAX_TTL_MS, kept.expires_at)
            assert.is_true(has_notification("Restored 1 loop(s)", "info"))
            assert.is_true(has_notification("dropped 2", "info"))
            assert.are.equal(1, count_notifications("Restored", "info"))
        end)

        it("assigns deterministic _seq ordering and caps restored loops at 50", function()
            local session = make_session()
            local record = make_record({
                ["000000ff"] = make_item("000000ff", { next_due_at = WALL0 + 600000 }),
                ["00000002"] = make_item("00000002", { next_due_at = WALL0 + 600000 }),
                ["0000000a"] = make_item("0000000a", { next_due_at = WALL0 + 600000 }),
            })
            local restored, dropped, err = Loop.restore(session, record, nil)
            assert.is_nil(err)
            assert.are.equal(3, restored)
            assert.are.equal(0, dropped)
            local list = Loop.list(session)
            assert.are.equal(3, #list)
            assert.are.equal("00000002", list[1].id)
            assert.are.equal("0000000a", list[2].id)
            assert.are.equal("000000ff", list[3].id)

            local many_session = make_session({ file_name = "many.jsonl" })
            local loops = {}
            for i = 1, 55 do
                local id = string.format("%08x", i)
                loops[id] = make_item(id, { next_due_at = WALL0 + 600000 })
            end
            local many_restored, many_dropped, many_err = Loop.restore(many_session, make_record(loops), nil)
            assert.is_nil(many_err)
            assert.are.equal(50, many_restored)
            assert.are.equal(5, many_dropped)
            assert.are.equal(50, #Loop.list(many_session))
            assert.is_not_nil(Loop.status(many_session, string.format("%08x", 1)))
            assert.is_not_nil(Loop.status(many_session, string.format("%08x", 50)))
            assert.is_nil(Loop.status(many_session, string.format("%08x", 51)))
        end)

        it("deletes the key record when nothing valid is restored", function()
            local session = make_session()
            local key = key_of(session)
            local record = make_record({
                ["deadbeef"] = make_item("deadbeef", { expires_at = wall - 1, created_at = wall - 10000 }),
            })
            Store.write(key, record)
            assert.is_true(file_exists(path_of(key)))
            local restored, dropped, err = Loop.restore(session, record, key)
            assert.is_nil(err)
            assert.are.equal(0, restored)
            assert.are.equal(1, dropped)
            assert.is_false(file_exists(path_of(key)))
            assert.is_false(Loop.has_state(session))
            assert.is_false(has_notification("Restored", "info"))

            local empty_session = make_session({ file_name = "empty.jsonl" })
            local empty_key = key_of(empty_session)
            Store.write(empty_key, empty_record())
            local r2, d2, e2 = Loop.restore(empty_session, empty_record(), empty_key)
            assert.is_nil(e2)
            assert.are.equal(0, r2)
            assert.are.equal(0, d2)
            assert.is_false(file_exists(path_of(empty_key)))
        end)

        it("refuses to clobber an existing state with loops and reports invalid records", function()
            local session = make_session()
            local existing = start_loop(session)
            local record = make_record({
                ["feedface"] = make_item("feedface", {}),
            })
            local restored, dropped, err = Loop.restore(session, record, key_of(session))
            assert.is_nil(restored)
            assert.are.equal(0, dropped)
            assert.is_string(err)
            local list = Loop.list(session)
            assert.are.equal(1, #list)
            assert.are.equal(existing.id, list[1].id)

            local r2, d2, e2 = Loop.restore(make_session(), nil, nil)
            assert.is_nil(r2)
            assert.are.equal(0, d2)
            assert.is_string(e2)
            local r3, d3, e3 = Loop.restore(make_session(), { version = 1, loops = "nope" }, nil)
            assert.is_nil(r3)
            assert.are.equal(0, d3)
            assert.is_string(e3)
            local r4, d4, e4 = Loop.restore(nil, record, nil)
            assert.is_nil(r4)
            assert.are.equal(0, d4)
            assert.is_string(e4)
        end)

        it("restores from a fallback key with owner_key and migrates on later save", function()
            local session = make_session({ session_file = false })
            local fallback = Store.fallback_key(session.id, session.cwd)
            assert.is_not_nil(fallback)
            local record = make_record({
                ["abcd0001"] = make_item("abcd0001", {
                    next_due_at = WALL0 + 600000,
                    prompt = "fallback restored",
                }),
            })
            Store.write(fallback, record)

            local restored, dropped, err = Loop.restore(session, record, fallback)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            assert.is_true(Loop.has_state(session))
            assert.are.equal("fallback restored", assert(Loop.status(session, "abcd0001")).prompt)

            -- The scheduled idle hook commits/normalizes under the fallback key.
            assert.is_true(vim.wait(200, function()
                return record_at(path_of(fallback)).loops["abcd0001"].state == "waiting"
            end, 5))
            assert.is_true(file_exists(path_of(fallback)))
            assert.are.equal("fallback restored", record_at(path_of(fallback)).loops["abcd0001"].prompt)

            -- Once the session file is known, the next dirty commit migrates keys.
            session.session_file = test_root .. "/sessions/after-restore.jsonl"
            local file_key = Store.file_key(session.session_file)
            assert.is_not_nil(file_key)
            assert.are_not.equal(fallback, file_key)
            assert(Loop.pause(session, "abcd0001"))
            assert.is_true(file_exists(path_of(file_key)))
            assert.is_false(file_exists(path_of(fallback)))
            local item = record_at(path_of(file_key)).loops["abcd0001"]
            assert.are.equal("paused", item.state)
        end)
    end)

    describe("clock conversion and drift", function()
        it("re-anchors saved times across a restart and clamps missed due times", function()
            local session = make_session({ file_name = "restart.jsonl" })
            local key = key_of(session)
            local loop = start_loop(session)
            respond(session.submissions[1])
            settle(session)
            assert.are.equal(MONO0 + 300000, assert(Loop.status(session, loop.id)).next_due_at)
            Loop.suspend(session)
            assert.is_true(file_exists(path_of(key)))

            now = MONO0 + 600000
            wall = WALL0 + 600000
            local session2 = make_session({ file_name = "restart.jsonl" })
            local record = Store.read(key)
            assert.is_not_nil(record)
            local restored, dropped, err = Loop.restore(session2, record, key)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local status = assert(Loop.status(session2, loop.id))
            assert.are.equal(MONO0, status.created_at)
            assert.are.equal(MONO0 + MAX_TTL_MS, status.expires_at)
            assert.are.equal(MONO0 + 600000, status.next_due_at)
        end)

        it("preserves future due times relative to elapsed wall time and drifts with wall jumps", function()
            local session = make_session({ file_name = "future.jsonl" })
            local loop = start_loop(session, { interval = "15m" })
            respond(session.submissions[1])
            settle(session)
            Loop.suspend(session)
            local key = key_of(session)
            local record = Store.read(key)

            now = MONO0 + 300000
            wall = WALL0 + 300000
            local session2 = make_session({ file_name = "future.jsonl" })
            local restored = assert(Loop.restore(session2, record, key))
            assert.are.equal(1, restored)
            assert.are.equal(MONO0 + 900000, assert(Loop.status(session2, loop.id)).next_due_at)

            local drift_record = make_record({
                ["dddd0001"] = make_item("dddd0001", {
                    created_at = WALL0 - 10000,
                    expires_at = WALL0 + DAY_MS,
                    next_due_at = WALL0 + 900000,
                }),
            })
            local session3 = make_session({ file_name = "drift.jsonl" })
            now = MONO0 + 1000
            wall = WALL0 + 800000
            local drift_restored = assert(Loop.restore(session3, drift_record, nil))
            assert.are.equal(1, drift_restored)
            assert.are.equal(MONO0 + 101000, assert(Loop.status(session3, "dddd0001")).next_due_at)
        end)
    end)

    describe("zero I/O guards", function()
        it("persist=false performs zero disk I/O and schedules no sweep", function()
            Config.options.loop.persist = false
            local session = make_session()
            local key = key_of(session)
            local _, counts, total = with_io_count(function()
                local loop = start_loop(session)
                respond(session.submissions[#session.submissions])
                settle(session)
                Loop.pause(session, loop.id)
                Loop.resume(session, loop.id)
                respond(session.submissions[#session.submissions])
                settle(session)
                Loop.run_now(session, loop.id)
                if session.submissions[#session.submissions].cb then
                    respond(session.submissions[#session.submissions])
                    settle(session)
                end
                Loop.stop(session, loop.id)
                local second = start_loop(session)
                respond(session.submissions[#session.submissions])
                settle(session)
                Loop.suspend(session)
                assert.is_not_nil(second.id)
                local other = make_session({ file_name = "other.jsonl" })
                Loop.discard(other)
                local r, d, e = Loop.restore(other, empty_record(), Store.key_for_session(other))
                assert.are.equal(0, r)
                assert.are.equal(0, d)
                assert.is_nil(e)
            end)
            assert.are.equal(0, total)
            assert.are.equal(0, counts.defer)
            assert.is_nil(uv.fs_stat(path_of(key)))
            assert.are.same({}, list_dir(base_dir))
        end)

        it("sessions without a key perform zero disk I/O and schedule no sweep", function()
            local sessions = {
                make_session({ id = false, session_file = false }),
                make_session({ id = "tmp-abc123", session_file = false }),
                make_session({ id = false, session_file = false, cwd = false }),
            }
            for _, session in ipairs(sessions) do
                assert.is_nil(Store.key_for_session(session))
                local _, counts, total = with_io_count(function()
                    local loop = start_loop(session)
                    respond(session.submissions[#session.submissions])
                    settle(session)
                    Loop.pause(session, loop.id)
                    Loop.resume(session, loop.id)
                    respond(session.submissions[#session.submissions])
                    settle(session)
                    Loop.run_now(session, loop.id)
                    if session.submissions[#session.submissions].cb then
                        respond(session.submissions[#session.submissions])
                        settle(session)
                    end
                    Loop.stop(session, loop.id)
                    local second = start_loop(session)
                    respond(session.submissions[#session.submissions])
                    settle(session)
                    Loop.suspend(session)
                    Loop.discard(session)
                    assert.is_not_nil(second.id)
                end)
                assert.are.equal(0, total)
                assert.are.equal(0, counts.defer)
            end
            assert.are.same({}, list_dir(base_dir))
        end)

        it("schedules the deferred sweep after the first save and not before", function()
            local session = make_session()
            local _, counts, total = with_io_count(function()
                local loop = start_loop(session)
                respond(session.submissions[#session.submissions])
                settle(session)
                Loop.pause(session, loop.id)
            end)
            assert.is_true(total > 0)
            assert.is_true((counts.fs_open or 0) > 0)
            assert.are.equal(1, counts.defer)
        end)
    end)

    describe("prompt metadata roundtrip", function()
        it("roundtrips prompt_source/prompt_path/prompt_truncated (#146) through save and restore", function()
            local project_file = test_cwd .. "/.pi/loop.md"
            vim.fn.mkdir(test_cwd .. "/.pi", "p")
            local fd = assert(uv.fs_open(project_file, "w", 420))
            local text = "project prompt from file"
            assert(uv.fs_write(fd, text, 0))
            assert(uv.fs_close(fd))

            local session = make_session({ file_name = "project-roundtrip.jsonl" })
            local key = key_of(session)
            local loop = assert(Loop.start(session, { interval = "5m" }))
            assert.are.equal("project", loop.prompt_source)
            assert.are.equal(project_file, loop.prompt_path)
            assert.is_nil(loop.prompt_truncated)
            assert.are.equal(text, loop.prompt)
            local record = record_at(path_of(key))
            local item = record.loops[loop.id]
            assert.are.equal("project", item.prompt_source)
            assert.are.equal(project_file, item.prompt_path)
            assert.is_nil(item.prompt_truncated)

            local trunc_session = make_session({ file_name = "trunc-roundtrip.jsonl" })
            local trunc_key = key_of(trunc_session)
            local big_text = string.rep("x", LoopPrompt.MAX_BYTES + 25)
            fd = assert(uv.fs_open(project_file, "w", 420))
            assert(uv.fs_write(fd, big_text, 0))
            assert(uv.fs_close(fd))
            local trunc_loop = assert(Loop.start(trunc_session, { interval = "5m" }))
            assert.are.equal("project", trunc_loop.prompt_source)
            assert.is_true(trunc_loop.prompt_truncated)
            local trunc_record = record_at(path_of(trunc_key))
            local trunc_item = trunc_record.loops[trunc_loop.id]
            assert.are.equal("project", trunc_item.prompt_source)
            assert.are.equal(project_file, trunc_item.prompt_path)
            assert.is_true(trunc_item.prompt_truncated)

            Loop.suspend(trunc_session)
            local restored_session = make_session({ file_name = "trunc-roundtrip.jsonl" })
            local restored, dropped, err = Loop.restore(restored_session, Store.read(trunc_key), trunc_key)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local restored_status = assert(Loop.status(restored_session, trunc_loop.id))
            assert.are.equal("project", restored_status.prompt_source)
            assert.are.equal(project_file, restored_status.prompt_path)
            assert.is_true(restored_status.prompt_truncated)
            assert.are.equal(LoopPrompt.MAX_BYTES, #restored_status.prompt)
        end)
    end)

    describe("test hooks", function()
        it("validates _set_wall_clock and _reset clears wall clock and store overrides", function()
            assert.is_truthy(pcall(function()
                Loop._set_wall_clock("not a function")
            end) == false)
            Config.options.loop.persist_dir = test_root .. "/configured-loops"
            Store._set_base_dir(test_root .. "/override-loops")
            assert.are.equal(test_root .. "/override-loops", Store.base_dir())
            Loop._reset()
            assert.are.equal(test_root .. "/configured-loops", Store.base_dir())
            Loop._set_wall_clock(function()
                return 123
            end)
            Loop._reset()
            Loop._set_clock(function()
                return MONO0
            end)
            Config.options.loop.persist_dir = nil
            Store._set_base_dir(base_dir)
            local session = make_session({ file_name = "default-wall.jsonl" })
            local key = key_of(session)
            local loop = start_loop(session)
            respond(session.submissions[#session.submissions])
            settle(session)
            local record = record_at(path_of(key))
            assert.is_true(record.saved_at > 1000000000000)
            assert.is_not_nil(record.loops[loop.id])
        end)
    end)
end)
