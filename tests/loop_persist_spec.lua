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

local function persist_days_from_civil(year, month, day)
    local y = year
    if month <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = month + (month > 2 and -3 or 9)
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

local function persist_epoch(year, month, day, hour, min, sec)
    return persist_days_from_civil(year, month, day) * 86400 + hour * 3600 + (min or 0) * 60 + (sec or 0)
end

local function persist_offset_value(offset_sec)
    if type(offset_sec) == "table" then
        return offset_sec.value
    end
    return offset_sec
end

local function make_persist_tz(offset_sec)
    return {
        zone = "fake",
        epoch_to_local = function(epoch_sec)
            local dt = os.date("!*t", math.floor(epoch_sec) + persist_offset_value(offset_sec))
            return { year = dt.year, month = dt.month, day = dt.day, hour = dt.hour, min = dt.min, sec = dt.sec }
        end,
        local_to_epochs = function(year, month, day, hour, min, sec)
            return { persist_epoch(year, month, day, hour, min, sec or 0) - persist_offset_value(offset_sec) }
        end,
    }
end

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

    describe("cron/at/tz persistence", function()
        local saved_cron_cfg
        local zone_calls
        local zone_providers
        local local_offset_ref

        local function start_cron(session, overrides)
            local opts =
                vim.tbl_extend("force", { prompt = "cron check", cron = "0 9 * * *", tz = "UTC" }, overrides or {})
            local loop, err = Loop.start(session, opts)
            assert.is_nil(err)
            assert.is_not_nil(loop)
            return loop
        end

        local function make_cron_item(id, overrides)
            local item = {
                id = id,
                prompt = "cron check",
                prompt_source = "literal",
                cron = "0 9 * * *",
                tz = "UTC",
                created_at = wall - 10000,
                expires_at = wall + DAY_MS,
                iterations = 0,
                state = "waiting",
            }
            for key, value in pairs(overrides or {}) do
                item[key] = value
            end
            return item
        end

        before_each(function()
            saved_cron_cfg = vim.deepcopy(Config.options.loop.cron)
            Config.options.loop.cron = { default_tz = nil, jitter_ms = 0 }
            zone_calls = {}
            zone_providers = {
                UTC = make_persist_tz(0),
                ["Asia/Shanghai"] = make_persist_tz(8 * 3600),
                ["America/New_York"] = make_persist_tz(-5 * 3600),
            }
            local_offset_ref = { value = 0 }
            local local_provider = make_persist_tz(local_offset_ref)
            Loop._set_tz_provider(function(zone)
                zone_calls[#zone_calls + 1] = zone
                if zone == nil or zone == "local" then
                    return local_provider
                end
                local provider = zone_providers[zone]
                if provider then
                    return provider
                end
                return nil, "unknown zone " .. tostring(zone)
            end)
        end)

        after_each(function()
            Config.options.loop.cron = saved_cron_cfg
            Loop._set_random(nil)
            Loop._set_tz_provider(nil)
        end)

        it("roundtrips cron/tz/next_wall_ms without interval_ms and keeps future wall on restore", function()
            local expected = persist_epoch(2023, 11, 15, 1, 0, 0) * 1000
            local session = make_session({ file_name = "cron-roundtrip.jsonl" })
            local key = key_of(session)
            local loop = start_cron(session, { tz = "Asia/Shanghai" })
            assert.are.equal(expected, loop.next_wall_ms)
            assert.are.equal("Asia/Shanghai", loop.tz)
            assert.is_nil(loop.interval_ms)

            local record = record_at(path_of(key))
            assert.are.equal(1, Store.VERSION)
            assert.are.equal(1, record.version)
            local item = record.loops[loop.id]
            assert.are.equal("0 9 * * *", item.cron)
            assert.are.equal("Asia/Shanghai", item.tz)
            assert.are.equal(expected, item.next_wall_ms)
            assert.are.same({ year = 2023, month = 11, day = 15, hour = 9, min = 0, sec = 0 }, item.next_local)
            assert.are.equal(0, item.next_jitter_ms)
            assert.is_nil(item.interval_ms)
            assert.is_nil(item.next_due_at)
            assert.are.equal("waiting", item.state)
            assert.is_true(#zone_calls > 0)

            Loop.suspend(session)
            local persisted = Store.read(key)
            assert.is_not_nil(persisted)
            local restored_session = make_session({ file_name = "cron-roundtrip.jsonl" })
            local restored, dropped, err = Loop.restore(restored_session, persisted, key)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local snap = assert(Loop.status(restored_session, loop.id))
            assert.are.equal("0 9 * * *", snap.cron)
            assert.are.equal("Asia/Shanghai", snap.tz)
            assert.are.equal(expected, snap.next_wall_ms)
            assert.are.equal(MONO0 + (expected - WALL0), snap.next_due_at)
            assert.are.equal("waiting", snap.state)
            assert.is_nil(snap.interval_ms)
            assert.are.equal(0, #restored_session.submissions)
            vim.wait(30, function()
                return false
            end, 5)
            assert.are.equal(0, #restored_session.submissions)
        end)

        it("remaps persisted local cron targets after a timezone change and preserves unchanged targets", function()
            local old_target = persist_epoch(2023, 11, 15, 9, 0, 0) * 1000
            local new_base = persist_epoch(2023, 11, 15, 7, 0, 0) * 1000
            Config.options.loop.cron.jitter_ms = 500
            Loop._set_random(function()
                return 200
            end)
            local save_session = make_session({ file_name = "cron-local-save.jsonl" })
            local save_key = key_of(save_session)
            local saved = start_cron(save_session, { prompt = "local check", tz = "local" })
            assert.is_nil(saved.tz)
            assert.are.equal(old_target + 200, saved.next_wall_ms)

            local record = record_at(path_of(save_key))
            assert.are.equal(1, Store.VERSION)
            assert.are.equal(1, record.version)
            local item = record.loops[saved.id]
            assert.are.equal(old_target + 200, item.next_wall_ms)
            assert.are.same({ year = 2023, month = 11, day = 15, hour = 9, min = 0, sec = 0 }, item.next_local)
            assert.are.equal(200, item.next_jitter_ms)

            Loop.suspend(save_session)
            local persisted = Store.read(save_key)
            assert.is_not_nil(persisted)

            -- Unchanged local timezone keeps the persisted future target.
            local same_session = make_session({ file_name = "cron-local-same.jsonl" })
            local same_restored, same_dropped, same_err = Loop.restore(same_session, persisted, nil)
            assert.is_nil(same_err)
            assert.are.equal(1, same_restored)
            assert.are.equal(0, same_dropped)
            Loop.on_session_idle(same_session)
            local same_snap = assert(Loop.status(same_session, saved.id))
            assert.are.equal(old_target + 200, same_snap.next_wall_ms)
            assert.are.equal(MONO0 + (old_target + 200 - WALL0), same_snap.next_due_at)
            assert.are.equal(0, #same_session.submissions)
            vim.wait(30, function()
                return false
            end, 5)
            assert.are.equal(old_target + 200, assert(Loop.status(same_session, saved.id)).next_wall_ms)

            -- Switching the local provider to +02:00 remaps 09:00 local to 07:00 UTC.
            local_offset_ref.value = 2 * 3600
            Loop._set_random(function()
                return 300
            end)
            local remap_session = make_session({ file_name = "cron-local-remap.jsonl" })
            local remap_restored, remap_dropped, remap_err = Loop.restore(remap_session, persisted, nil)
            assert.is_nil(remap_err)
            assert.are.equal(1, remap_restored)
            assert.are.equal(0, remap_dropped)
            Loop.on_session_idle(remap_session)
            local remap_snap = assert(Loop.status(remap_session, saved.id))
            assert.are.equal(new_base + 300, remap_snap.next_wall_ms)
            assert.are.equal(MONO0 + (new_base + 300 - WALL0), remap_snap.next_due_at)
            assert.are.equal(0, #remap_session.submissions)

            -- Legacy local records without persisted local fields safely recompute.
            Loop._set_random(function()
                return 0
            end)
            local legacy_item = make_cron_item("ffff0001", { next_wall_ms = old_target })
            legacy_item.tz = nil
            local legacy_session = make_session({ file_name = "cron-local-legacy.jsonl" })
            local legacy_restored, legacy_dropped, legacy_err =
                Loop.restore(legacy_session, make_record({ ["ffff0001"] = legacy_item }), nil)
            assert.is_nil(legacy_err)
            assert.are.equal(1, legacy_restored)
            assert.are.equal(0, legacy_dropped)
            Loop.on_session_idle(legacy_session)
            local legacy_snap = assert(Loop.status(legacy_session, "ffff0001"))
            assert.are.equal(new_base, legacy_snap.next_wall_ms)
            assert.are.equal(MONO0 + (new_base - WALL0), legacy_snap.next_due_at)
            assert.are.equal(0, #legacy_session.submissions)
        end)

        it("preserves a future next_wall and recomputes overdue or missing targets strictly in the future", function()
            local expected = persist_epoch(2023, 11, 15, 9, 0, 0) * 1000
            local future_target = expected + 1234000
            local session = make_session({ file_name = "cron-restore.jsonl" })
            local record = make_record({
                ["aaaa0001"] = make_cron_item("aaaa0001", { next_wall_ms = future_target }),
                ["aaaa0002"] = make_cron_item("aaaa0002", { next_wall_ms = wall - 1000 }),
                ["aaaa0003"] = make_cron_item("aaaa0003"),
            })
            local restored, dropped, err = Loop.restore(session, record, nil)
            assert.is_nil(err)
            assert.are.equal(3, restored)
            assert.are.equal(0, dropped)

            local kept = assert(Loop.status(session, "aaaa0001"))
            assert.are.equal(future_target, kept.next_wall_ms)
            assert.are.equal(MONO0 + (future_target - WALL0), kept.next_due_at)

            local overdue = assert(Loop.status(session, "aaaa0002"))
            assert.are.equal(expected, overdue.next_wall_ms)
            assert.are.equal(MONO0 + (expected - WALL0), overdue.next_due_at)
            assert.is_true(overdue.next_wall_ms > wall)
            assert.is_true(overdue.next_due_at > MONO0)

            local missing = assert(Loop.status(session, "aaaa0003"))
            assert.are.equal(expected, missing.next_wall_ms)
            assert.are.equal(MONO0 + (expected - WALL0), missing.next_due_at)
            assert.are.equal(0, #session.submissions)
        end)

        it("normalizes running cron records to waiting and recomputes next future", function()
            local expected = persist_epoch(2023, 11, 15, 9, 0, 0) * 1000
            local session = make_session({ file_name = "cron-running.jsonl" })
            local record = make_record({
                ["bbbb0001"] = make_cron_item("bbbb0001", {
                    state = "running",
                    next_wall_ms = wall + 3 * DAY_MS,
                }),
                ["bbbb0002"] = make_cron_item("bbbb0002", { state = "running" }),
            })
            local restored, dropped, err = Loop.restore(session, record, nil)
            assert.is_nil(err)
            assert.are.equal(2, restored)
            assert.are.equal(0, dropped)
            for _, id in ipairs({ "bbbb0001", "bbbb0002" }) do
                local snap = assert(Loop.status(session, id))
                assert.are.equal("waiting", snap.state)
                assert.are.equal(expected, snap.next_wall_ms)
                assert.are.equal(MONO0 + (expected - WALL0), snap.next_due_at)
            end

            local extra_session = make_session({ file_name = "cron-extra-running.jsonl" })
            local extra_key = key_of(extra_session)
            local extra_loop = start_cron(extra_session)
            local extra_target = extra_loop.next_wall_ms
            assert(Loop.run_now(extra_session, extra_loop.id))
            local extra_record = record_at(path_of(extra_key))
            local extra_item = extra_record.loops[extra_loop.id]
            assert.are.equal("waiting", extra_item.state)
            assert.are.equal(extra_target, extra_item.next_wall_ms)
            assert.is_nil(extra_item.next_due_at)
            assert.is_nil(extra_item.interval_ms)

            local scheduled_session = make_session({ file_name = "cron-scheduled-running.jsonl" })
            local scheduled_key = key_of(scheduled_session)
            local scheduled_loop = start_cron(scheduled_session)
            now = scheduled_loop.next_due_at
            wall = scheduled_loop.next_wall_ms
            Loop._tick()
            assert.are.equal(1, #scheduled_session.submissions)
            local scheduled_record = record_at(path_of(scheduled_key))
            local scheduled_item = scheduled_record.loops[scheduled_loop.id]
            assert.are.equal("waiting", scheduled_item.state)
            assert.is_nil(scheduled_item.next_wall_ms)
            assert.is_nil(scheduled_item.next_due_at)
            assert.is_nil(scheduled_item.interval_ms)

            local restored_session = make_session({ file_name = "cron-scheduled-restored.jsonl" })
            local reread = Store.read(scheduled_key)
            local r2, d2, e2 = Loop.restore(restored_session, reread, nil)
            assert.is_nil(e2)
            assert.are.equal(1, r2)
            assert.are.equal(0, d2)
            local next_day = persist_epoch(2023, 11, 16, 9, 0, 0) * 1000
            local restored_snap = assert(Loop.status(restored_session, scheduled_loop.id))
            assert.are.equal("waiting", restored_snap.state)
            assert.are.equal(next_day, restored_snap.next_wall_ms)
        end)

        it("keeps paused cron state without due or next_wall and ignores stale wall", function()
            local session = make_session({ file_name = "cron-paused.jsonl" })
            local key = key_of(session)
            local loop = start_cron(session)
            assert(Loop.pause(session, loop.id))
            local record = record_at(path_of(key))
            local item = record.loops[loop.id]
            assert.are.equal("paused", item.state)
            assert.are.equal("paused by user", item.paused_reason)
            assert.is_nil(item.next_wall_ms)
            assert.is_nil(item.next_due_at)
            assert.is_nil(item.interval_ms)
            local snap = assert(Loop.status(session, loop.id))
            assert.is_nil(snap.next_wall_ms)
            assert.is_nil(snap.next_due_at)

            local restored_session = make_session({ file_name = "cron-paused-restored.jsonl" })
            local paused_record = make_record({
                ["cccc0001"] = make_cron_item("cccc0001", {
                    state = "paused",
                    paused_reason = "aborted by user",
                    next_wall_ms = wall + DAY_MS,
                }),
            })
            local restored, dropped, err = Loop.restore(restored_session, paused_record, nil)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local restored_snap = assert(Loop.status(restored_session, "cccc0001"))
            assert.are.equal("paused", restored_snap.state)
            assert.are.equal("aborted by user", restored_snap.paused_reason)
            assert.is_nil(restored_snap.next_due_at)
            assert.is_nil(restored_snap.next_wall_ms)
            vim.wait(30, function()
                return false
            end, 5)
            assert.are.equal(0, #restored_session.submissions)
        end)

        it("drops invalid cron/tz/interval records and leaves interval records unchanged", function()
            local valid_expected = persist_epoch(2023, 11, 15, 9, 0, 0) * 1000
            local session = make_session({ file_name = "cron-invalid.jsonl" })
            local invalid_items = {
                ["dddd0001"] = make_cron_item("dddd0001", { cron = "bad" }),
                ["dddd0002"] = make_cron_item("dddd0002", { cron = 42 }),
                ["dddd0003"] = make_cron_item("dddd0003", { tz = "Nowhere" }),
                ["dddd0004"] = make_cron_item("dddd0004", { tz = 42 }),
                ["dddd0005"] = make_cron_item("dddd0005", { interval_ms = 300000 }),
                ["dddd0006"] = make_cron_item("dddd0006", { expires_at = wall - 1, created_at = wall - 10000 }),
            }
            invalid_items["cccc0001"] = make_cron_item("cccc0001")
            local record = make_record(invalid_items)
            local restored, dropped, err = Loop.restore(session, record, nil)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(6, dropped)
            assert.is_not_nil(Loop.status(session, "cccc0001"))
            for id in pairs(invalid_items) do
                if id ~= "cccc0001" then
                    assert.is_nil(Loop.status(session, id), "invalid record " .. id .. " must be dropped")
                end
            end
            local valid = assert(Loop.status(session, "cccc0001"))
            assert.are.equal(valid_expected, valid.next_wall_ms)
            assert.are.equal(1, Store.VERSION)

            local interval_session = make_session({ file_name = "interval-unchanged.jsonl" })
            local interval_key = key_of(interval_session)
            local interval_loop = start_loop(interval_session)
            local interval_record = record_at(path_of(interval_key))
            local interval_item = interval_record.loops[interval_loop.id]
            assert.are.equal(300000, interval_item.interval_ms)
            assert.is_nil(interval_item.cron)
            assert.is_nil(interval_item.tz)
            assert.is_nil(interval_item.next_wall_ms)
            assert.is_not_nil(interval_item.next_due_at)

            Loop.suspend(interval_session)
            local restored_interval_session = make_session({ file_name = "interval-unchanged.jsonl" })
            local r2, d2, e2 = Loop.restore(restored_interval_session, Store.read(interval_key), interval_key)
            assert.is_nil(e2)
            assert.are.equal(1, r2)
            assert.are.equal(0, d2)
            local interval_snap = assert(Loop.status(restored_interval_session, interval_loop.id))
            assert.are.equal(300000, interval_snap.interval_ms)
            assert.is_nil(interval_snap.cron)
            assert.is_nil(interval_snap.tz)
            assert.is_nil(interval_snap.next_wall_ms)
        end)

        it("applies jitter deterministically when restoring overdue cron records", function()
            local expected = persist_epoch(2023, 11, 15, 9, 0, 0) * 1000
            Config.options.loop.cron.jitter_ms = 500
            local max_seen = nil
            Loop._set_random(function(max)
                max_seen = max
                return 250
            end)
            local session = make_session({ file_name = "cron-jitter.jsonl" })
            local record = make_record({
                ["eeee0001"] = make_cron_item("eeee0001", { next_wall_ms = wall - 1000 }),
            })
            local restored, dropped, err = Loop.restore(session, record, nil)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            assert.are.equal(500, max_seen)
            local snap = assert(Loop.status(session, "eeee0001"))
            assert.are.equal(expected + 250, snap.next_wall_ms)
            assert.are.equal(MONO0 + (expected + 250 - WALL0), snap.next_due_at)
        end)
    end)

    describe("self-paced persistence (#145)", function()
        it("saves and restores pace and last_delay fields with wall/mono conversion", function()
            local session = make_session({ file_name = "self-paced-roundtrip.jsonl" })
            local key = key_of(session)
            local loop = assert(Loop.start(session, { prompt = "paced", interval = "5m", pace = "auto" }))
            assert.are.equal(1, Store.VERSION)
            respond(session.submissions[1])
            advance_window(10000)
            settle(session, { final_text = '<!-- pi-loop next=2m reason="waiting for CI" -->' })

            local record = record_at(path_of(key))
            assert.are.equal(1, record.version)
            local item = record.loops[loop.id]
            assert.are.equal("auto", item.pace)
            assert.are.equal(300000, item.interval_ms)
            assert.are.equal(120000, item.last_delay_ms)
            assert.are.equal("waiting for CI", item.last_delay_reason)
            assert.are.equal(wall, item.last_paced_at)
            assert.are.equal("marker", item.last_delay_source)
            assert.are.equal(wall + 120000, item.next_due_at)
            assert.is_nil(item._self_paced_warn_source)

            Loop.suspend(session)
            local persisted = Store.read(key)
            assert.is_not_nil(persisted)
            local restored_session = make_session({ file_name = "self-paced-roundtrip.jsonl" })
            local restored, dropped, err = Loop.restore(restored_session, persisted, key)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local snap = assert(Loop.status(restored_session, loop.id))
            assert.are.equal("auto", snap.pace)
            assert.is_true(snap.self_paced)
            assert.are.equal(300000, snap.interval_ms)
            assert.are.equal(120000, snap.last_delay_ms)
            assert.are.equal("waiting for CI", snap.last_delay_reason)
            assert.are.equal(now, snap.last_paced_at)
            assert.are.equal("marker", snap.last_delay_source)
            assert.are.equal(now + 120000, snap.next_due_at)
            assert.is_nil(snap._self_paced_warn_source)
            assert.is_nil(snap._next_local)

            Loop.suspend(restored_session)
            local roundtrip_key = key_of(restored_session)
            local second = Store.read(key)
            local second_session = make_session({ file_name = "self-paced-roundtrip.jsonl" })
            local r2, d2, e2 = Loop.restore(second_session, second, key)
            assert.is_nil(e2)
            assert.are.equal(1, r2)
            assert.are.equal(0, d2)
            local snap2 = assert(Loop.status(second_session, loop.id))
            assert.are.equal("auto", snap2.pace)
            assert.are.equal(now, snap2.last_paced_at)
            assert.are.equal(120000, snap2.last_delay_ms)
            assert.are.equal(roundtrip_key, key_of(second_session))
        end)

        it("decodes legacy records without pace as fixed", function()
            local session = make_session({ file_name = "legacy-fixed.jsonl" })
            local record = make_record({
                ["abcd0001"] = make_item("abcd0001", {
                    interval_ms = 300000,
                    next_due_at = wall + 60000,
                }),
            })
            local restored, dropped, err = Loop.restore(session, record, nil)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local snap = assert(Loop.status(session, "abcd0001"))
            assert.are.equal("fixed", snap.pace)
            assert.is_false(snap.self_paced)
            assert.is_nil(snap.last_delay_ms)
            assert.is_nil(snap.last_delay_reason)
            assert.is_nil(snap.last_paced_at)
            assert.is_nil(snap.last_delay_source)
            assert.are.equal(300000, snap.interval_ms)
            assert.are.equal(MONO0 + 60000, snap.next_due_at)

            local saved = make_session({ file_name = "fixed-saved.jsonl" })
            local key = key_of(saved)
            local loop = assert(Loop.start(saved, { prompt = "fixed", interval = "5m" }))
            respond(saved.submissions[1])
            settle(saved)
            local item = record_at(path_of(key)).loops[loop.id]
            assert.are.equal("fixed", item.pace)
            assert.is_nil(item.last_delay_ms)
            assert.is_nil(item.last_delay_source)
        end)

        it("rejects invalid pace, auto+cron/at records and invalid last-delay fields", function()
            local session = make_session()
            local auto_cron = make_item("dada0001", { pace = "auto", cron = "0 9 * * *" })
            auto_cron.interval_ms = nil
            local cases = {
                { label = "pace invalid string", item = make_item("deadbeef", { pace = "bogus" }) },
                { label = "pace number", item = make_item("deadbeef", { pace = 42 }) },
                { label = "pace auto with cron", item = auto_cron },
                { label = "pace auto with at", item = make_item("deadbeef", { pace = "auto", at = "09:00" }) },
                { label = "last_delay_ms zero", item = make_item("deadbeef", { pace = "auto", last_delay_ms = 0 }) },
                {
                    label = "last_delay_ms negative",
                    item = make_item("deadbeef", { pace = "auto", last_delay_ms = -1 }),
                },
                {
                    label = "last_delay_ms fraction",
                    item = make_item("deadbeef", { pace = "auto", last_delay_ms = 1.5 }),
                },
                {
                    label = "last_delay_ms string",
                    item = make_item("deadbeef", { pace = "auto", last_delay_ms = "5m" }),
                },
                {
                    label = "last_delay_ms infinite",
                    item = make_item("deadbeef", { pace = "auto", last_delay_ms = math.huge }),
                },
                {
                    label = "last_delay_reason non-string",
                    item = make_item("deadbeef", { pace = "auto", last_delay_reason = 42 }),
                },
                {
                    label = "last_paced_at string",
                    item = make_item("deadbeef", { pace = "auto", last_paced_at = "yesterday" }),
                },
                {
                    label = "last_paced_at NaN",
                    item = make_item("deadbeef", { pace = "auto", last_paced_at = 0 / 0 }),
                },
                {
                    label = "last_delay_source invalid",
                    item = make_item("deadbeef", { pace = "auto", last_delay_source = "bogus" }),
                },
                {
                    label = "last_delay_source empty",
                    item = make_item("deadbeef", { pace = "auto", last_delay_source = "" }),
                },
                {
                    label = "fixed with invalid last delay",
                    item = make_item("deadbeef", { last_delay_ms = 0 }),
                },
            }
            for _, case in ipairs(cases) do
                local restored, dropped, err = Loop.restore(session, make_record({ ["deadbeef"] = case.item }), nil)
                assert.is_nil(err, case.label)
                assert.are.equal(0, restored, case.label)
                assert.are.equal(1, dropped, case.label)
                assert.is_false(Loop.has_state(session), case.label)
            end

            local valid = make_session({ file_name = "valid-pace.jsonl" })
            local valid_item = make_item("beef0001", {
                pace = "auto",
                last_delay_ms = 120000,
                last_delay_reason = "ok",
                last_paced_at = wall,
                last_delay_source = "marker",
            })
            local restored, dropped, err = Loop.restore(valid, make_record({ ["beef0001"] = valid_item }), nil)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local snap = assert(Loop.status(valid, "beef0001"))
            assert.is_true(snap.self_paced)
            assert.are.equal(120000, snap.last_delay_ms)
            assert.are.equal("ok", snap.last_delay_reason)
            assert.are.equal(MONO0, snap.last_paced_at)
            assert.are.equal("marker", snap.last_delay_source)
        end)

        it("preserves paused and fallback/clamp fields through save and restore", function()
            Config.options.loop.self_paced = { min_interval_ms = 120000, max_interval_ms = 300000 }
            local paused_session = make_session({ file_name = "paused-clamp.jsonl" })
            local key = key_of(paused_session)
            local loop = assert(Loop.start(paused_session, { prompt = "paused", interval = "5m", pace = "auto" }))
            respond(paused_session.submissions[1])
            advance_window(5000)
            settle(paused_session, { final_text = '<!-- pi-loop next=10m reason="capped" -->' })
            assert(Loop.pause(paused_session, loop.id))
            local paused_record = record_at(path_of(key)).loops[loop.id]
            assert.are.equal("paused", paused_record.state)
            assert.is_nil(paused_record.next_due_at)
            assert.are.equal("auto", paused_record.pace)
            assert.are.equal(300000, paused_record.last_delay_ms)
            assert.are.equal("capped", paused_record.last_delay_reason)
            assert.are.equal("clamp", paused_record.last_delay_source)
            assert.are.equal(wall, paused_record.last_paced_at)

            Loop.suspend(paused_session)
            local restored_session = make_session({ file_name = "paused-clamp.jsonl" })
            local restored, dropped, err = Loop.restore(restored_session, Store.read(key), key)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local paused_snap = assert(Loop.status(restored_session, loop.id))
            assert.are.equal("paused", paused_snap.state)
            assert.is_nil(paused_snap.next_due_at)
            assert.are.equal("auto", paused_snap.pace)
            assert.is_true(paused_snap.self_paced)
            assert.are.equal(300000, paused_snap.last_delay_ms)
            assert.are.equal("capped", paused_snap.last_delay_reason)
            assert.are.equal("clamp", paused_snap.last_delay_source)
            assert.are.equal(now, paused_snap.last_paced_at)
            vim.wait(30, function()
                return false
            end, 5)
            assert.are.equal(0, #restored_session.submissions)

            local fallback_session = make_session({ file_name = "paused-fallback.jsonl" })
            local fallback_key = key_of(fallback_session)
            local fallback_loop =
                assert(Loop.start(fallback_session, { prompt = "fallback", interval = "5m", pace = "auto" }))
            respond(fallback_session.submissions[1])
            settle(fallback_session, { final_text = "no marker" })
            assert(Loop.pause(fallback_session, fallback_loop.id))
            local fallback_record = record_at(path_of(fallback_key)).loops[fallback_loop.id]
            assert.are.equal("fallback", fallback_record.last_delay_source)
            assert.are.equal(300000, fallback_record.last_delay_ms)
            assert.is_nil(fallback_record.last_delay_reason)

            Loop.suspend(fallback_session)
            local fallback_restored_session = make_session({ file_name = "paused-fallback.jsonl" })
            local r2, d2, e2 = Loop.restore(fallback_restored_session, Store.read(fallback_key), fallback_key)
            assert.is_nil(e2)
            assert.are.equal(1, r2)
            assert.are.equal(0, d2)
            local fallback_snap = assert(Loop.status(fallback_restored_session, fallback_loop.id))
            assert.are.equal("paused", fallback_snap.state)
            assert.are.equal("fallback", fallback_snap.last_delay_source)
            assert.are.equal(300000, fallback_snap.last_delay_ms)
            assert.is_nil(fallback_snap.last_delay_reason)
            assert.is_nil(fallback_snap.next_due_at)
        end)

        it("persists extra source and restores auto scheduling catch-up from interval due", function()
            local session = make_session({ file_name = "extra-source.jsonl" })
            local key = key_of(session)
            local loop = assert(Loop.start(session, { prompt = "extra", interval = "5m", pace = "auto" }))
            respond(session.submissions[1])
            settle(session, { final_text = '<!-- pi-loop next=2m reason="base" -->' })
            local due = assert(Loop.status(session, loop.id)).next_due_at
            advance_window(10000)
            assert(Loop.run_now(session, loop.id))
            local extra_sub = session.submissions[2]
            respond(extra_sub)
            settle(session, { final_text = '<!-- pi-loop next=90s reason="extra" -->' })
            local record = record_at(path_of(key))
            local item = record.loops[loop.id]
            assert.are.equal("extra", item.last_delay_source)
            assert.are.equal(90000, item.last_delay_ms)
            assert.are.equal("extra", item.last_delay_reason)
            assert.are.equal(WALL0 + 120000, item.next_due_at)
            assert.are.equal(due, now + (item.next_due_at - wall))

            Loop.suspend(session)
            local restored_session = make_session({ file_name = "extra-source.jsonl" })
            local restored, dropped, err = Loop.restore(restored_session, Store.read(key), key)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local snap = assert(Loop.status(restored_session, loop.id))
            assert.is_true(snap.self_paced)
            assert.are.equal("extra", snap.last_delay_source)
            assert.are.equal(90000, snap.last_delay_ms)
            assert.are.equal("extra", snap.last_delay_reason)
            assert.are.equal(now + 110000, snap.next_due_at)
        end)
    end)
    describe("fresh context and round persistence (#147)", function()
        local saved_subsessions
        local spawn_calls
        local trim_calls
        local cancel_calls

        before_each(function()
            saved_subsessions = package.loaded["pi.subsessions"]
            spawn_calls = {}
            trim_calls = {}
            cancel_calls = {}
            package.loaded["pi.subsessions"] = {
                spawn_round = function(session, opts, handlers)
                    local call = { session = session, opts = opts, handlers = handlers }
                    spawn_calls[#spawn_calls + 1] = call
                    call.handle = {
                        cancel = function(reason)
                            cancel_calls[#cancel_calls + 1] = { call = call, reason = reason }
                        end,
                    }
                    return call.handle
                end,
                trim_rounds = function(session, loop_id, keep)
                    trim_calls[#trim_calls + 1] = { session = session, loop_id = loop_id, keep = keep }
                end,
                clear_rounds = function() end,
                interrupt_round = function() end,
            }
        end)

        after_each(function()
            Loop._reset()
            package.loaded["pi.subsessions"] = saved_subsessions
        end)

        it("saves context/round fields and roundtrips completed, running and reuse rounds", function()
            local session = make_session({ file_name = "fresh-roundtrip.jsonl" })
            local key = key_of(session)
            local loop = assert(Loop.start(session, { prompt = "fresh work", interval = "5m", context = "fresh" }))
            assert.are.equal(1, #spawn_calls)
            assert.are.equal("fresh", record_at(path_of(key)).loops[loop.id].context)

            spawn_calls[1].handlers.on_started({
                id = "round-child-1",
                session_file = "/tmp/round-child-1.jsonl",
            })
            local item = record_at(path_of(key)).loops[loop.id]
            assert.are.equal("fresh", item.context)
            assert.are.equal("round-child-1", item.round_session_id)
            assert.are.equal("/tmp/round-child-1.jsonl", item.round_session_file)
            assert.are.equal("running", item.round_status)
            assert.are.equal("waiting", item.state)

            spawn_calls[1].handlers.on_settled({
                session_id = "round-child-1",
                session_file = "/tmp/round-child-1.jsonl",
                aborted = false,
                error = false,
                final_text = "round done",
                status = "completed",
            })
            item = record_at(path_of(key)).loops[loop.id]
            assert.are.equal("completed", item.round_status)
            assert.are.equal("fresh", item.context)
            assert.are.equal(1, #trim_calls)
            assert.are.equal(5, trim_calls[1].keep)

            Loop.suspend(session)
            local persisted = Store.read(key)
            assert.are.equal("completed", persisted.loops[loop.id].round_status)
            local restored_session = make_session({ file_name = "fresh-roundtrip.jsonl" })
            local restored, dropped, err = Loop.restore(restored_session, persisted, key)
            assert.is_nil(err)
            assert.are.equal(1, restored)
            assert.are.equal(0, dropped)
            local snap = assert(Loop.status(restored_session, loop.id))
            assert.are.equal("fresh", snap.context)
            assert.are.equal("round-child-1", snap.round_session_id)
            assert.are.equal("/tmp/round-child-1.jsonl", snap.round_session_file)
            assert.are.equal("completed", snap.round_status)

            local running_session = make_session({ file_name = "fresh-running.jsonl" })
            local running_key = key_of(running_session)
            local running_loop =
                assert(Loop.start(running_session, { prompt = "running fresh", interval = "5m", context = "fresh" }))
            local running_call = spawn_calls[2]
            running_call.handlers.on_started({
                id = "round-running-2",
                session_file = "/tmp/round-running-2.jsonl",
            })
            Loop.suspend(running_session)
            assert.are.equal(1, #cancel_calls)
            local running_item = record_at(path_of(running_key)).loops[running_loop.id]
            assert.are.equal("interrupted", running_item.round_status)
            assert.are.equal("waiting", running_item.state)
            assert.are.equal("round-running-2", running_item.round_session_id)

            local restored_running_session = make_session({ file_name = "fresh-running.jsonl" })
            local r2, d2, e2 = Loop.restore(restored_running_session, Store.read(running_key), running_key)
            assert.is_nil(e2)
            assert.are.equal(1, r2)
            assert.are.equal(0, d2)
            local running_snap = assert(Loop.status(restored_running_session, running_loop.id))
            assert.are.equal("fresh", running_snap.context)
            assert.are.equal("interrupted", running_snap.round_status)
            assert.are.equal("round-running-2", running_snap.round_session_id)

            local reuse_session = make_session({ file_name = "reuse-round.jsonl" })
            local reuse_key = key_of(reuse_session)
            local reuse_loop = start_loop(reuse_session)
            local reuse_item = record_at(path_of(reuse_key)).loops[reuse_loop.id]
            assert.are.equal("reuse", reuse_item.context)
            assert.are.equal("running", reuse_item.round_status)
            assert.are.equal(reuse_session.id, reuse_item.round_session_id)
            assert.are.equal(reuse_session.session_file, reuse_item.round_session_file)
            respond(reuse_session.submissions[1])
            settle(reuse_session)
            assert.are.equal("completed", record_at(path_of(reuse_key)).loops[reuse_loop.id].round_status)
        end)

        it("decodes legacy context as reuse and drops invalid context/round fields", function()
            local legacy_session = make_session({ file_name = "legacy-context.jsonl" })
            local legacy_restored, legacy_dropped, legacy_err = Loop.restore(
                legacy_session,
                make_record({ ["abcd0001"] = make_item("abcd0001", { next_due_at = wall + 60000 }) }),
                nil
            )
            assert.is_nil(legacy_err)
            assert.are.equal(1, legacy_restored)
            assert.are.equal(0, legacy_dropped)
            local legacy_snap = assert(Loop.status(legacy_session, "abcd0001"))
            assert.are.equal("reuse", legacy_snap.context)
            assert.is_nil(legacy_snap.round_session_id)
            assert.is_nil(legacy_snap.round_session_file)
            assert.is_nil(legacy_snap.round_status)

            local fresh_session = make_session({ file_name = "fresh-legacy-round.jsonl" })
            local fresh_item = make_item("abcd0002", {
                context = "fresh",
                round_session_id = "legacy-round",
                round_session_file = "/tmp/legacy-round.jsonl",
                round_status = "running",
            })
            local fresh_restored, fresh_dropped, fresh_err =
                Loop.restore(fresh_session, make_record({ ["abcd0002"] = fresh_item }), nil)
            assert.is_nil(fresh_err)
            assert.are.equal(1, fresh_restored)
            assert.are.equal(0, fresh_dropped)
            local fresh_snap = assert(Loop.status(fresh_session, "abcd0002"))
            assert.are.equal("fresh", fresh_snap.context)
            assert.are.equal("legacy-round", fresh_snap.round_session_id)
            assert.are.equal("/tmp/legacy-round.jsonl", fresh_snap.round_session_file)
            assert.are.equal("interrupted", fresh_snap.round_status)

            local invalid_session = make_session()
            local cases = {
                { label = "context invalid", item = make_item("deadbeef", { context = "bogus" }) },
                { label = "context number", item = make_item("deadbeef", { context = 42 }) },
                { label = "round id number", item = make_item("deadbeef", { round_session_id = 42 }) },
                { label = "round id empty", item = make_item("deadbeef", { round_session_id = "" }) },
                { label = "round file number", item = make_item("deadbeef", { round_session_file = 42 }) },
                { label = "round file empty", item = make_item("deadbeef", { round_session_file = "" }) },
                { label = "round status invalid", item = make_item("deadbeef", { round_status = "bogus" }) },
                { label = "round status number", item = make_item("deadbeef", { round_status = 42 }) },
            }
            for _, case in ipairs(cases) do
                local restored, dropped, err =
                    Loop.restore(invalid_session, make_record({ ["deadbeef"] = case.item }), nil)
                assert.is_nil(err, case.label)
                assert.are.equal(0, restored, case.label)
                assert.are.equal(1, dropped, case.label)
                assert.is_false(Loop.has_state(invalid_session), case.label)
            end
        end)
    end)
end)
