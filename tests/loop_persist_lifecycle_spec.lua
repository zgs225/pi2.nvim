-- Manager lifecycle + integration tests for timed-loop persistence (#143).
-- Hermetic: real manager + fake RPC/chat callbacks, temp persistence dir and
-- isolated agent dir (G17/G18).

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local Store = require("pi.loop_store")
local Manager = require("pi.sessions.manager")
local CompactionState = require("pi.compaction.state")

Config.setup({})

local next_session = 0
local store_dir
local project_dir
local saved_loop_module
local saved_loop_cfg

---@return table
local function make_record(tag)
    return {
        version = 1,
        saved_at = 0,
        loops = {
            ab12cd34 = {
                id = "ab12cd34",
                prompt = tag or "check",
                prompt_source = "literal",
                interval_ms = 60000,
                created_at = 0,
                expires_at = 3600000,
                state = "waiting",
                iterations = 0,
            },
        },
    }
end

---@param log? table[]
---@return table
local function make_chat(log)
    local chat = {}
    local mt = {
        __index = function()
            return function() end
        end,
    }
    function chat:is_streaming()
        return false
    end
    function chat:is_compacting()
        return false
    end
    function chat:is_retrying()
        return false
    end
    function chat:set_replaying(value)
        self._replaying = value
        if log then
            log[#log + 1] = { kind = "replaying", value = value }
        end
    end
    function chat:clear()
        if log then
            log[#log + 1] = { kind = "chat_clear" }
        end
    end
    function chat:clear_placeholder() end
    function chat:show_loading() end
    function chat:ensure_shown_and_focus_prompt() end
    function chat:on_error() end
    function chat:bind_agent() end
    function chat:set_cwd() end
    function chat:set_loop_summary() end
    function chat:show_startup_block() end
    function chat:update_state() end
    function chat:hide() end
    function chat:dispose() end
    return setmetatable(chat, mt)
end

---@param handlers? table
---@param log? table[]
---@return table
local function make_rpc(handlers, log)
    local rpc = {
        _running = true,
        _stopped = false,
        _sent = {},
    }
    function rpc:is_running()
        return self._running
    end
    function rpc:stop()
        self._stopped = true
        self._running = false
        if log then
            log[#log + 1] = { kind = "rpc_stop" }
        end
    end
    function rpc:send(msg, cb)
        self._sent[#self._sent + 1] = msg
        if log then
            log[#log + 1] = { kind = "send", type = msg.type }
        end
        local handler = handlers and handlers[msg.type]
        if handler == false then
            return false
        end
        if type(handler) == "function" then
            local result = handler(msg, cb)
            if result ~= nil and cb then
                cb(result)
            end
            return true
        end
        if handler ~= nil then
            if cb then
                cb(handler)
            end
            return true
        end
        if cb then
            cb({ success = true, data = {} })
        end
        return true
    end
    return rpc
end

---@param opts? table
---@return pi.Session
local function make_session(opts)
    opts = opts or {}
    next_session = next_session + 1
    local log = opts.log
    local session = {
        id = opts.id or ("persist-session-" .. next_session),
        cwd = opts.cwd or project_dir,
        session_file = opts.session_file,
        rpc = opts.rpc or make_rpc(opts.handlers, log),
        chat = opts.chat == nil and make_chat(log) or opts.chat,
        attention = { pending = {} },
        startup_announcements = {},
        system_errors = {},
        changed_files = {},
        compaction = CompactionState.new(),
    }
    return session
end

---@param session pi.Session
---@param tag? string
---@return string? key
local function seed_record(session, tag)
    local key = Store.key_for_session(session)
    assert.is_string(key, "session needs a stable store key")
    assert.is_true(Store.write(key, make_record(tag)))
    return key
end

---@param session pi.Session
---@param tag? string
---@return string? key
local function seed_fallback_record(session, tag)
    local keys = Store.keys_for_session(session)
    assert.is_string(keys.fallback, "session needs a fallback key")
    assert.is_true(Store.write(keys.fallback, make_record(tag)))
    return keys.fallback
end

---@param opts? table
---@return table fake, table calls
local function install_fake_loop(opts)
    opts = opts or {}
    local log = opts.log
    local core_like = opts.core_like ~= false
    local calls = {
        suspend = 0,
        discard = 0,
        restore = 0,
        has_state = 0,
        discards = {},
        restores = {},
        memory = {},
    }
    local fake = {}
    function fake.suspend(session)
        calls.suspend = calls.suspend + 1
        calls.memory[session] = nil
        if log then
            log[#log + 1] = { kind = "suspend", session = session }
        end
    end
    function fake.discard(session, old_keys)
        calls.discard = calls.discard + 1
        calls.memory[session] = nil
        local list = {}
        if type(old_keys) == "string" then
            list[#list + 1] = old_keys
        elseif type(old_keys) == "table" then
            for _, key in ipairs(old_keys) do
                if type(key) == "string" and key ~= "" then
                    list[#list + 1] = key
                end
            end
        end
        local deleted = {}
        local combined = {}
        for _, key in ipairs(list) do
            combined[key] = true
        end
        if core_like then
            local keys = Store.keys_for_session(session)
            if type(keys.file) == "string" and keys.file ~= "" then
                combined[keys.file] = true
            end
            if type(keys.fallback) == "string" and keys.fallback ~= "" then
                combined[keys.fallback] = true
            end
        end
        for key in pairs(combined) do
            Store.delete(key)
            deleted[#deleted + 1] = key
        end
        table.sort(deleted)
        calls.discards[#calls.discards + 1] = {
            session = session,
            old_keys = vim.deepcopy(old_keys),
            deleted = deleted,
        }
        if log then
            log[#log + 1] = { kind = "discard", old_keys = vim.deepcopy(old_keys), deleted = deleted }
        end
    end
    function fake.has_state(session)
        calls.has_state = calls.has_state + 1
        if type(opts.has_state) == "function" then
            return opts.has_state(session) == true
        end
        return calls.memory[session] == true
    end
    function fake.restore(session, record, key)
        calls.restore = calls.restore + 1
        calls.memory[session] = true
        calls.restores[#calls.restores + 1] = {
            session = session,
            record = record,
            key = key,
        }
        if log then
            log[#log + 1] = { kind = "restore", record = record, key = key }
        end
        return 1, 0, nil
    end
    package.loaded["pi.loop"] = fake
    return fake, calls
end

---@param pred fun(): boolean
---@param ms? integer
---@return boolean
local function wait_until(pred, ms)
    return vim.wait(ms or 2000, pred, 10)
end

describe("loop persistence manager lifecycle", function()
    before_each(function()
        saved_loop_module = package.loaded["pi.loop"]
        package.loaded["pi.loop"] = nil
        saved_loop_cfg = vim.deepcopy(Config.options.loop)
        Config.options.loop = vim.tbl_deep_extend("force", Config.options.loop or {}, {
            persist = true,
            persist_dir = nil,
        })
        Manager._reset()
        Store._reset()
        store_dir = vim.fn.tempname()
        Store._set_base_dir(store_dir)
        project_dir = vim.fn.tempname()
        vim.fn.mkdir(project_dir, "p")
        next_session = 0
    end)

    after_each(function()
        Manager._reset()
        Store._reset()
        package.loaded["pi.loop"] = saved_loop_module
        Config.options.loop = saved_loop_cfg
        pcall(vim.fn.delete, store_dir, "rf")
        pcall(vim.fn.delete, project_dir, "rf")
        isolate_env.check(iso)
    end)

    describe("suspend paths keep the persisted record", function()
        it("detach/tab close suspends without deleting the saved file", function()
            local log = {}
            local _, calls = install_fake_loop({ log = log })
            local session = make_session({ log = log })
            session.session_file = project_dir .. "/detach.jsonl"
            local key = seed_record(session)
            vim.cmd("tabnew")
            local tab = vim.api.nvim_get_current_tabpage()
            Manager._register_for_test(session)
            Manager.bind_chat(session, session.chat, tab)
            vim.cmd("tabclose")
            Manager.cleanup()

            assert.are.equal(1, calls.suspend)
            assert.is_nil(calls.memory[session])
            assert.is_nil(session.attached_tab)
            assert.is_not_nil(Store.read(key), "detach must keep the persisted record")
        end)

        it("close_session suspends before stopping RPC (detached and attached)", function()
            local log = {}
            local _, calls = install_fake_loop({ log = log })
            local detached = make_session({ log = log })
            detached.session_file = project_dir .. "/closed-detached.jsonl"
            local key_detached = seed_record(detached)
            Manager._register_for_test(detached)
            Manager.close_session(detached)
            assert.is_true(calls.suspend >= 1)
            assert.is_true(detached.rpc._stopped)
            assert.is_not_nil(Store.read(key_detached), "close_session must keep the saved record")
            local suspend_idx, stop_idx
            for i, entry in ipairs(log) do
                if entry.kind == "suspend" and suspend_idx == nil then
                    suspend_idx = i
                elseif entry.kind == "rpc_stop" and stop_idx == nil then
                    stop_idx = i
                end
            end
            assert.is_true(suspend_idx ~= nil and stop_idx ~= nil and suspend_idx < stop_idx)

            log = {}
            local attached = make_session({ log = log })
            attached.session_file = project_dir .. "/closed-attached.jsonl"
            local key_attached = seed_record(attached)
            local tab = vim.api.nvim_get_current_tabpage()
            Manager._register_for_test(attached)
            Manager.bind_chat(attached, attached.chat, tab)
            Manager.close_session(attached)
            assert.is_true(calls.suspend >= 2)
            assert.is_not_nil(Store.read(key_attached), "attached close must keep the saved record")
            assert.is_nil(attached.attached_tab)
        end)

        it("PiStop/M.stop suspends before stopping RPC and keeps the file", function()
            local log = {}
            local _, calls = install_fake_loop({ log = log })
            local session = make_session({ log = log })
            session.session_file = project_dir .. "/pistop.jsonl"
            local key = seed_record(session)
            local tab = vim.api.nvim_get_current_tabpage()
            Manager._register_for_test(session)
            Manager.bind_chat(session, session.chat, tab)

            Manager.stop()

            assert.is_true(calls.suspend >= 1)
            assert.is_true(session.rpc._stopped)
            assert.is_not_nil(Store.read(key), "PiStop must keep the saved record")
            local suspend_idx, stop_idx
            for i, entry in ipairs(log) do
                if entry.kind == "suspend" and suspend_idx == nil then
                    suspend_idx = i
                elseif entry.kind == "rpc_stop" and stop_idx == nil then
                    stop_idx = i
                end
            end
            assert.is_true(suspend_idx ~= nil and stop_idx ~= nil and suspend_idx < stop_idx)
        end)

        it("_process_exit suspends without deleting the record", function()
            local _, calls = install_fake_loop({})
            local session = make_session({})
            session.session_file = project_dir .. "/exit.jsonl"
            local key = seed_record(session)
            Manager._register_for_test(session)

            Manager.handle_event(session, { type = "_process_exit", code = 0 })

            assert.is_true(calls.suspend >= 1)
            assert.is_not_nil(Store.read(key), "process exit must keep the saved record")
        end)

        it("VimLeavePre suspends every registered session synchronously", function()
            local log = {}
            local _, calls = install_fake_loop({ log = log })
            local a = make_session({ log = log })
            a.session_file = project_dir .. "/leave-a.jsonl"
            local b = make_session({ log = log })
            b.session_file = project_dir .. "/leave-b.jsonl"
            local key_a = seed_record(a)
            local key_b = seed_record(b)
            Manager._register_for_test(a)
            Manager._register_for_test(b)
            Manager.setup_autocmds()

            vim.api.nvim_exec_autocmds("VimLeavePre", {})

            assert.is_true(calls.suspend >= 2)
            assert.is_not_nil(Store.read(key_a))
            assert.is_not_nil(Store.read(key_b))
        end)
    end)

    describe("conversation replacement discards the old record", function()
        it("/new deletes old keys and latches off restoration", function()
            local log = {}
            local _, calls = install_fake_loop({ log = log })
            local session = make_session({
                log = log,
                handlers = {
                    abort = { success = true, data = {} },
                    new_session = { success = true, data = {} },
                    get_state = function()
                        return {
                            success = true,
                            data = {
                                sessionId = "new-session-id",
                                sessionFile = project_dir .. "/new.jsonl",
                            },
                        }
                    end,
                },
            })
            session.session_file = project_dir .. "/old.jsonl"
            local old_key = seed_record(session)
            local fallback_key = seed_fallback_record(session)
            local tab = vim.api.nvim_get_current_tabpage()
            Manager._register_for_test(session)
            Manager.bind_chat(session, session.chat, tab)

            require("pi").new_session()
            assert.is_true(wait_until(function()
                return calls.discard >= 1
            end))
            assert.is_true(wait_until(function()
                return session._loop_restore_done == true
            end))

            assert.is_nil(Store.read(old_key), "/new must delete the old file record")
            assert.is_nil(Store.read(fallback_key), "/new must delete the old fallback record")
            assert.are.equal(0, calls.restore, "/new must not restore the old loops")
            local first = calls.discards[1]
            assert.is_table(first.old_keys)
            local seen = {}
            for _, key in ipairs(first.old_keys) do
                seen[key] = true
            end
            assert.is_true(seen[old_key] == true)
            assert.is_true(seen[fallback_key] == true)
        end)

        it("reload_messages deletes the same-file record and never resurrects it", function()
            local log = {}
            local fake, calls = install_fake_loop({ log = log })
            fake.restore = function(session, record, key)
                calls.restore = calls.restore + 1
                calls.restores[#calls.restores + 1] = { session = session, record = record, key = key }
                return 1, 0, nil
            end
            local session = make_session({ log = log })
            session.session_file = project_dir .. "/tree.jsonl"
            local key = seed_record(session)

            Manager.reload_messages(session)
            assert.is_nil(Store.read(key), "reload_messages must delete the old record immediately")
            assert.is_true(session._loop_restore_done == true)

            assert.is_true(wait_until(function()
                return #session.rpc._sent >= 1
            end))
            vim.wait(80, function()
                return false
            end)
            Manager.refresh_state(session)
            vim.wait(80, function()
                return false
            end)

            assert.are.equal(0, calls.restore, "same-file tree reload must not restore old loops")
            assert.is_nil(Store.read(key))
        end)

        it("reload_messages deletes the old record when a fork switches files", function()
            local _, calls = install_fake_loop({})
            local session = make_session({})
            session.session_file = project_dir .. "/fork-old.jsonl"
            local old_key = seed_record(session)

            Manager.reload_messages(session)
            session.session_file = project_dir .. "/fork-new.jsonl"
            Manager.refresh_state(session)
            vim.wait(80, function()
                return false
            end)

            assert.is_nil(Store.read(old_key))
            assert.are.equal(0, calls.restore)
            assert.is_true(session._loop_restore_done == true)
        end)
    end)

    describe("load_session identity transition", function()
        it("captures old keys before overwrite, deletes old record, restores target after replay", function()
            local log = {}
            local _, calls = install_fake_loop({
                log = log,
                has_state = function()
                    return false
                end,
            })
            local session = make_session({
                log = log,
                handlers = {
                    switch_session = { success = true, data = {} },
                    get_state = function()
                        return {
                            success = true,
                            data = {
                                sessionId = "persist-target-id",
                                sessionFile = project_dir .. "/target.jsonl",
                            },
                        }
                    end,
                    get_messages = function()
                        return { success = true, data = { messages = {} } }
                    end,
                },
            })
            session.session_file = project_dir .. "/source.jsonl"
            local old_key = seed_record(session, "old")
            local target_session = {
                id = "persist-target-id",
                cwd = project_dir,
                session_file = project_dir .. "/target.jsonl",
            }
            local target_key = seed_record(target_session, "target")

            local done_ok = nil
            Manager.load_session_path(session, project_dir .. "/target.jsonl", function(ok)
                done_ok = ok
            end, { rebind_parent_context = true })

            -- The replay has not completed yet: no restore may have happened.
            assert.are.equal(0, calls.restore, "restore must wait for message replay")
            assert.is_nil(Store.read(old_key), "old record must be deleted on switch")

            assert.is_true(wait_until(function()
                return done_ok ~= nil
            end))
            assert.is_true(done_ok)
            assert.is_true(wait_until(function()
                return calls.restore == 1
            end))

            assert.is_nil(session._loop_replay_pending)
            assert.is_true(session._loop_restore_done == true)
            assert.is_not_nil(Store.read(target_key), "same-file target record must survive")
            local restore = calls.restores[1]
            assert.are.equal(target_key, restore.key)
            assert.are.equal("target", restore.record.loops.ab12cd34.prompt)

            local replay_idx, restore_idx
            for i, entry in ipairs(log) do
                if entry.kind == "replaying" and entry.value == true and replay_idx == nil then
                    replay_idx = i
                elseif entry.kind == "restore" and restore_idx == nil then
                    restore_idx = i
                end
            end
            assert.is_true(replay_idx ~= nil and restore_idx ~= nil and replay_idx < restore_idx)
        end)

        it("same-file reopen keeps the target record and still restores it", function()
            local log = {}
            local _, calls = install_fake_loop({
                log = log,
                has_state = function()
                    return false
                end,
            })
            local path = project_dir .. "/same.jsonl"
            local session = make_session({
                log = log,
                handlers = {
                    switch_session = { success = true, data = {} },
                    get_state = function()
                        return {
                            success = true,
                            data = {
                                sessionId = "persist-same-id",
                                sessionFile = path,
                            },
                        }
                    end,
                    get_messages = function()
                        return { success = true, data = { messages = {} } }
                    end,
                },
            })
            session.session_file = path
            local key = seed_record(session, "keep")

            local done_ok = nil
            Manager.load_session_path(session, path, function(ok)
                done_ok = ok
            end, { rebind_parent_context = true })

            assert.is_not_nil(Store.read(key), "same-file reopen must not delete the target record")
            assert.are.equal(0, calls.discard, "same-file reopen must suspend, never discard")
            assert.are.equal(1, calls.suspend, "same-file reopen must flush/suspend in-memory loops")
            assert.is_true(wait_until(function()
                return done_ok ~= nil and calls.restore == 1
            end))
            assert.is_true(done_ok)
            assert.are.equal(key, calls.restores[1].key)
            assert.are.equal("keep", calls.restores[1].record.loops.ab12cd34.prompt)
            assert.is_not_nil(Store.read(key))
        end)

        it("same-file reopen with the real pi.loop keeps the persisted record and restores it", function()
            local saved_loops_ui = package.loaded["pi.ui.loops"]
            package.loaded["pi.ui.loops"] = { on_loop_change = function() end }
            package.loaded["pi.loop"] = nil
            local Loop = require("pi.loop")
            Loop._reset()
            Store._set_base_dir(store_dir)
            local mono = 5000000
            local wall = 1700000000000
            Loop._set_clock(function()
                return mono
            end)
            Loop._set_wall_clock(function()
                return wall
            end)

            local path = project_dir .. "/same-real.jsonl"
            local session
            session = make_session({
                handlers = {
                    switch_session = { success = true, data = {} },
                    get_state = function()
                        return {
                            success = true,
                            data = {
                                sessionId = session.id,
                                sessionFile = path,
                            },
                        }
                    end,
                    get_messages = function()
                        return { success = true, data = { messages = {} } }
                    end,
                },
            })
            session.session_file = path
            session._detached_busy = true
            session.chat.submit_loop_prompt = function()
                return true
            end
            local started = assert(Loop.start(session, { prompt = "same file loop", interval = "5m" }))
            local key = Store.key_for_session(session)
            assert.is_true(Loop.has_state(session))
            assert.is_not_nil(Store.read(key))

            local real_restore = Loop.restore
            local restore_calls = {}
            Loop.restore = function(sess, record, record_key)
                restore_calls[#restore_calls + 1] = {
                    session = sess,
                    record = record,
                    key = record_key,
                }
                return real_restore(sess, record, record_key)
            end

            local ok, err = pcall(function()
                local done_ok = nil
                Manager.load_session_path(session, path, function(ok_done)
                    done_ok = ok_done
                end, { rebind_parent_context = true })

                assert.is_true(done_ok == nil or done_ok ~= false)
                assert.is_not_nil(Store.read(key), "same-file real-core reopen must keep the record")
                assert.are.equal(0, #restore_calls, "restore must wait for replay")
                assert.is_true(wait_until(function()
                    return done_ok ~= nil and #restore_calls == 1
                end))
                assert.is_true(done_ok)
                assert.is_not_nil(Store.read(key), "target record must still exist after reopen")
                assert.are.equal(key, restore_calls[1].key)
                assert.are.equal("same file loop", restore_calls[1].record.loops[started.id].prompt)
                assert.is_true(Loop.has_state(session))
                local loops = Loop.list(session)
                assert.are.equal(1, #loops)
                assert.are.equal(started.id, loops[1].id)
            end)
            Loop.restore = real_restore
            Loop._reset()
            package.loaded["pi.loop"] = nil
            package.loaded["pi.ui.loops"] = saved_loops_ui
            assert(ok, err)
        end)

        it("rebind_parent_context=false preserves in-memory loops and never discards", function()
            local log = {}
            local calls
            local _, installed_calls = install_fake_loop({
                log = log,
                has_state = function(session)
                    return calls.memory[session] == true
                end,
            })
            calls = installed_calls
            local path = project_dir .. "/view-child.jsonl"
            local session = make_session({
                log = log,
                handlers = {
                    switch_session = { success = true, data = {} },
                    get_messages = function()
                        return { success = true, data = { messages = {} } }
                    end,
                },
            })
            session.session_file = project_dir .. "/view-parent.jsonl"
            local parent_key = seed_record(session, "parent")
            calls.memory[session] = true
            local target = { id = session.id, cwd = project_dir, session_file = path }
            local target_key = seed_record(target, "child")

            local done_ok = nil
            Manager.load_session_path(session, path, function(ok)
                done_ok = ok
            end, { rebind_parent_context = false })

            assert.is_true(wait_until(function()
                return done_ok ~= nil
            end))
            assert.is_true(done_ok)
            assert.are.equal(0, calls.discard, "view switch must not discard loops or records")
            assert.are.equal(0, calls.restore, "existing in-memory loops must win over the file record")
            assert.is_not_nil(Store.read(parent_key), "old conversation record must be preserved")
            assert.is_not_nil(Store.read(target_key))
            assert.is_true(session._loop_restore_done == true)
        end)

        it("rebind_parent_context=false restores target record only when no in-memory state exists", function()
            local log = {}
            local _, calls = install_fake_loop({
                log = log,
                has_state = function()
                    return false
                end,
            })
            local path = project_dir .. "/view-child-restore.jsonl"
            local session
            session = make_session({
                log = log,
                handlers = {
                    switch_session = { success = true, data = {} },
                    get_state = function()
                        return {
                            success = true,
                            data = { sessionId = session.id, sessionFile = path },
                        }
                    end,
                    get_messages = function()
                        return { success = true, data = { messages = {} } }
                    end,
                },
            })
            local target = { id = session.id, cwd = project_dir, session_file = path }
            local target_key = seed_record(target, "view-child")

            local done_ok = nil
            Manager.load_session_path(session, path, function(ok)
                done_ok = ok
            end, { rebind_parent_context = false })

            assert.is_true(wait_until(function()
                return done_ok ~= nil and calls.restore == 1
            end))
            assert.is_true(done_ok)
            assert.are.equal(0, calls.discard)
            assert.are.equal(target_key, calls.restores[1].key)
            assert.are.equal("view-child", calls.restores[1].record.loops.ab12cd34.prompt)
            assert.is_true(session._loop_restore_done == true)
        end)

        it("cancelled/failed load clears replay pending without discarding", function()
            local _, calls = install_fake_loop({})
            for _, mode in ipairs({ "fail", "cancel" }) do
                local session = make_session({
                    handlers = {
                        switch_session = function()
                            if mode == "fail" then
                                return { success = false, error = "nope" }
                            end
                            return { success = true, data = { cancelled = true } }
                        end,
                    },
                })
                session.session_file = project_dir .. "/cancel-" .. mode .. ".jsonl"
                local key = seed_record(session)
                local cb_ok = nil
                Manager.load_session_path(session, project_dir .. "/other-" .. mode .. ".jsonl", function(ok)
                    cb_ok = ok
                end)
                assert.is_true(wait_until(function()
                    return cb_ok ~= nil
                end))
                assert.is_false(cb_ok)
                assert.is_nil(session._loop_replay_pending)
                assert.is_not_nil(Store.read(key), "failed/cancelled switch must keep the old record")
                assert.are.equal(0, calls.discard)
            end
        end)
    end)

    describe("restore identity, fallback migration and latch", function()
        it("restores after get_state capture and latches against duplicate reads", function()
            local log = {}
            local _, calls = install_fake_loop({
                log = log,
                has_state = function()
                    return false
                end,
            })
            local session
            session = make_session({
                log = log,
                handlers = {
                    get_state = function()
                        return {
                            success = true,
                            data = {
                                sessionId = session.id,
                                sessionFile = session.session_file,
                            },
                        }
                    end,
                },
            })
            session.session_file = project_dir .. "/refresh.jsonl"
            local key = seed_record(session, "refresh")

            local real_read = Store.read
            local reads = 0
            Store.read = function(k)
                reads = reads + 1
                return real_read(k)
            end
            local ok, err = pcall(function()
                Manager.refresh_state(session)
                assert.is_true(wait_until(function()
                    return calls.restore == 1
                end))
                Manager.refresh_state(session)
                Manager.refresh_state(session)
                vim.wait(80, function()
                    return false
                end)
            end)
            Store.read = real_read
            assert(ok, err)
            assert.are.equal(1, reads, "restore latch must prevent duplicate store reads")
            assert.are.equal(1, calls.restore)
            assert.is_true(session._loop_restore_done == true)
            assert.are.equal(key, calls.restores[1].key)
            assert.are.equal("refresh", calls.restores[1].record.loops.ab12cd34.prompt)
        end)

        it("does not read or latch while chat is missing, then restores once chat binds", function()
            local _, calls = install_fake_loop({
                has_state = function()
                    return false
                end,
            })
            local session
            session = make_session({
                chat = false,
                handlers = {
                    get_state = function()
                        return {
                            success = true,
                            data = { sessionId = session.id, sessionFile = session.session_file },
                        }
                    end,
                },
            })
            session.chat = nil
            session.session_file = project_dir .. "/no-chat.jsonl"
            local key = seed_record(session, "chat-later")

            local real_read = Store.read
            local reads = 0
            Store.read = function(k)
                reads = reads + 1
                return real_read(k)
            end
            local ok, err = pcall(function()
                Manager.refresh_state(session)
                vim.wait(60, function()
                    return false
                end)
                assert.are.equal(0, reads, "no chat means no store lookup")
                assert.is_nil(session._loop_restore_done)
                session.chat = make_chat()
                Manager.refresh_state(session)
                assert.is_true(wait_until(function()
                    return calls.restore == 1
                end))
            end)
            Store.read = real_read
            assert(ok, err)
            assert.are.equal(1, reads)
            assert.is_true(session._loop_restore_done == true)
            assert.are.equal(key, calls.restores[1].key)
        end)

        it("falls back to the stable fallback key and migrates it to the primary file key", function()
            local _, calls = install_fake_loop({
                has_state = function()
                    return false
                end,
            })
            local session = make_session({})
            session.session_file = project_dir .. "/migrate.jsonl"
            local keys = Store.keys_for_session(session)
            assert.is_string(keys.file)
            assert.is_string(keys.fallback)
            assert.is_true(Store.write(keys.fallback, make_record("fallback")))
            assert.is_nil(Store.read(keys.file))

            Manager.refresh_state(session)
            assert.is_true(wait_until(function()
                return calls.restore == 1
            end))
            assert.are.equal(keys.file, calls.restores[1].key)
            assert.are.equal("fallback", calls.restores[1].record.loops.ab12cd34.prompt)
            assert.is_not_nil(Store.read(keys.file), "fallback record must migrate to primary key")
            assert.is_nil(Store.read(keys.fallback), "fallback record must be deleted after write success")
        end)

        it("keeps the fallback owner key when migration write fails", function()
            local _, calls = install_fake_loop({
                has_state = function()
                    return false
                end,
            })
            local session = make_session({})
            session.session_file = project_dir .. "/migrate-fail.jsonl"
            local keys = Store.keys_for_session(session)
            assert.is_true(Store.write(keys.fallback, make_record("fallback-kept")))
            local real_write = Store.write
            Store.write = function()
                return false, "disk full"
            end
            local ok, err = pcall(function()
                Manager.refresh_state(session)
                assert.is_true(wait_until(function()
                    return calls.restore == 1
                end))
            end)
            Store.write = real_write
            assert(ok, err)
            assert.are.equal(keys.fallback, calls.restores[1].key)
            assert.is_nil(Store.read(keys.file))
            assert.is_not_nil(Store.read(keys.fallback))
        end)

        it("latches done on missing/corrupt records without loading pi.loop", function()
            package.loaded["pi.loop"] = nil
            local session
            session = make_session({
                handlers = {
                    get_state = function()
                        return {
                            success = true,
                            data = { sessionId = session.id, sessionFile = session.session_file },
                        }
                    end,
                },
            })
            session.session_file = project_dir .. "/missing.jsonl"
            local real_read = Store.read
            local reads = 0
            Store.read = function(k)
                reads = reads + 1
                return real_read(k)
            end
            local ok, err = pcall(function()
                Manager.refresh_state(session)
                vim.wait(60, function()
                    return false
                end)
                -- Primary missing then stable fallback missing: one lookup
                -- pass, both latched done.
                assert.are.equal(2, reads)
                assert.is_true(session._loop_restore_done == true)
                assert.is_nil(package.loaded["pi.loop"])
                Manager.refresh_state(session)
                vim.wait(60, function()
                    return false
                end)
                assert.are.equal(2, reads, "missing record latch prevents re-reads")
            end)
            Store.read = real_read
            assert(ok, err)

            local corrupt
            corrupt = make_session({
                handlers = {
                    get_state = function()
                        return {
                            success = true,
                            data = { sessionId = corrupt.id, sessionFile = corrupt.session_file },
                        }
                    end,
                },
            })
            corrupt.session_file = project_dir .. "/corrupt.jsonl"
            local corrupt_key = Store.key_for_session(corrupt)
            vim.fn.mkdir(store_dir, "p")
            local f = assert(io.open(Store.path(corrupt_key), "w"))
            f:write("{not json")
            f:close()
            Manager.refresh_state(corrupt)
            vim.wait(80, function()
                return false
            end)
            assert.is_true(corrupt._loop_restore_done == true)
            assert.is_nil(package.loaded["pi.loop"])
        end)

        it("persist=false skips reads and leaves restore retryable", function()
            local _, calls = install_fake_loop({
                has_state = function()
                    return false
                end,
            })
            Config.options.loop.persist = false
            local session = make_session({})
            session.session_file = project_dir .. "/disabled.jsonl"
            local real_read = Store.read
            local reads = 0
            Store.read = function(k)
                reads = reads + 1
                return real_read(k)
            end
            local ok, err = pcall(function()
                Manager.refresh_state(session)
                vim.wait(60, function()
                    return false
                end)
            end)
            Store.read = real_read
            assert(ok, err)
            assert.are.equal(0, reads)
            assert.are.equal(0, calls.restore)
            assert.is_nil(session._loop_restore_done)

            Config.options.loop.persist = true
            local key = seed_record(session, "enabled-again")
            Manager.refresh_state(session)
            assert.is_true(wait_until(function()
                return calls.restore == 1
            end))
            assert.are.equal(key, calls.restores[1].key)
        end)

        it("notifies settled/idle only when pi.loop is loaded", function()
            package.loaded["pi.loop"] = nil
            local session = make_session({})
            Manager.handle_event(session, {
                type = "agent_settled",
                aborted = false,
            })
            assert.is_nil(package.loaded["pi.loop"])

            local settled = 0
            local idle = 0
            package.loaded["pi.loop"] = {
                on_session_settled = function()
                    settled = settled + 1
                end,
                on_session_idle = function()
                    idle = idle + 1
                end,
            }
            Manager.handle_event(session, { type = "agent_settled", aborted = false })
            Manager.handle_event(session, { type = "compaction_end" })
            assert.is_true(wait_until(function()
                return settled == 1 and idle >= 1
            end))
        end)
    end)
end)
