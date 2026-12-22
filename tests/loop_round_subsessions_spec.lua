-- Dedicated loop-round subsession role (Gitea #147 plan A).
--
-- Hermetic: temp manifest/batch paths, fake detached sessions, stub
-- close_session, no real pi process/git/network.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")
local Batch = require("pi.subsessions.batch")
local Message = require("pi.subsessions.message")
local Reaper = require("pi.subsessions.reaper")
local Subsessions = require("pi.subsessions")
local Sessions = require("pi.sessions.manager")
local Filter = require("pi.subsessions.sessions_list")
local SessionList = require("pi.ui.sessions")

Config.setup({})

---@param pred fun(): boolean
---@param what string
local function wait_until(pred, what)
    assert.is_true(vim.wait(3000, pred, 10), what)
end

---@param id string
---@param stop_reason string
---@param text? string
---@return string path
local function write_session_jsonl(id, stop_reason, text)
    local path = vim.fn.tempname() .. "-round-session.jsonl"
    local f = assert(io.open(path, "w"))
    f:write(vim.json.encode({ type = "session", id = id, timestamp = Manifest.iso_now() }) .. "\n")
    local content = text and { { type = "text", text = text } } or {}
    f:write(vim.json.encode({
        type = "message",
        message = {
            role = "assistant",
            stopReason = stop_reason,
            content = content,
        },
    }) .. "\n")
    f:close()
    return path
end

describe("loop round subsessions", function()
    local manifest_tmp
    local batch_tmp
    local workspace
    local real_manifest_path
    local real_create_detached
    local real_close_session
    local real_close
    local real_ensure_id
    local real_subagent
    local real_viewer
    local created
    local closed_ids
    local tmp_files
    local viewer_override

    ---@param id string
    ---@param file string
    ---@param opts? table
    ---@return table
    local function make_rpc(id, file, opts)
        opts = opts or {}
        local rpc = { sent = {}, pending = {}, stopped = false }
        function rpc:is_running()
            return not self.stopped
        end
        function rpc:stop()
            self.stopped = true
        end
        function rpc:send(cmd, cb)
            self.sent[#self.sent + 1] = cmd
            if cmd.type == "get_state" then
                if opts.hold_get_state then
                    self.pending.get_state = cb
                elseif cb then
                    local reply = opts.get_state or { success = true, data = { sessionId = id, sessionFile = file } }
                    vim.schedule(function()
                        cb(reply)
                    end)
                end
            elseif cmd.type == "set_model" then
                if cb then
                    cb(
                        opts.model_failure and { success = false, error = "Model not found: mock/bad" }
                            or { success = true }
                    )
                end
            elseif cmd.type == "get_available_models" then
                if cb then
                    cb({ success = true, data = { models = { { provider = "mock", id = "good" } } } })
                end
            elseif cmd.type == "set_thinking_level" then
                if cb then
                    cb({ success = true })
                end
            elseif cmd.type == "prompt" then
                if opts.hold_prompt then
                    self.pending.prompt = cb
                elseif cb then
                    cb(opts.prompt_failure and { success = false, error = opts.prompt_failure } or { success = true })
                end
            else
                if cb then
                    cb({ success = true, data = { disposition = "queued" } })
                end
            end
            return not self.stopped
        end
        return rpc
    end

    ---@param opts? table
    local function install_create(opts)
        opts = opts or {}
        Sessions.create_detached = function(tab, create_opts)
            local n = #created + 1
            local sid = opts.session_id or ("round-child-" .. n)
            local file = opts.file or (vim.fn.tempname() .. "-round-" .. n .. ".jsonl")
            local session = {
                id = "tmp-round-" .. n,
                rpc = make_rpc(sid, file, opts),
                attention = { pending = {} },
                cwd = create_opts and create_opts.cwd,
            }
            created[#created + 1] = {
                tab = tab,
                opts = create_opts,
                session = session,
                id = sid,
                file = file,
            }
            Sessions._register_for_test(session)
            return session
        end
    end

    before_each(function()
        workspace = vim.fn.tempname() .. "-workspace"
        manifest_tmp = vim.fn.tempname() .. "-round-manifest.json"
        batch_tmp = vim.fn.tempname() .. "-round-batches.json"
        created = {}
        closed_ids = {}
        tmp_files = {}
        viewer_override = nil
        Config.setup({})
        Config.options.subagent = vim.deepcopy(Config.options.subagent)
        Manifest._reset()
        Batch._reset()
        Batch._set_path(batch_tmp)
        Reaper._reset()
        Sessions._reset()
        SessionList._reset()
        real_manifest_path = Manifest.path
        Manifest.path = function()
            return manifest_tmp
        end
        real_create_detached = Sessions.create_detached
        real_close_session = Sessions.close_session
        real_close = Subsessions.close
        real_ensure_id = Sessions.ensure_id
        real_subagent = vim.deepcopy(Config.options.subagent)
        real_viewer = package.loaded["pi.ui.subsession_viewer"]
        install_create()
        Sessions.close_session = function(session)
            closed_ids[#closed_ids + 1] = session.id
            if session.rpc and session.rpc.stop then
                session.rpc:stop()
            end
            if real_close_session then
                real_close_session(session)
            end
        end
        package.loaded["pi.ui.subsession_viewer"] = {
            viewed_child_id = function()
                return viewer_override
            end,
        }
    end)

    after_each(function()
        Sessions.create_detached = real_create_detached
        Sessions.close_session = real_close_session
        Subsessions.close = real_close
        Sessions.ensure_id = real_ensure_id
        package.loaded["pi.ui.subsession_viewer"] = real_viewer
        Config.options.subagent = real_subagent
        Manifest.path = real_manifest_path
        Manifest._reset()
        Batch._reset()
        Reaper._reset()
        Sessions._reset()
        SessionList._reset()
        Config.setup({})
        pcall(os.remove, manifest_tmp)
        pcall(os.remove, batch_tmp)
        for _, path in ipairs(tmp_files) do
            pcall(os.remove, path)
        end
    end)

    ---@param id? string
    ---@param cwd? string
    ---@return table
    local function parent_session(id, cwd)
        return {
            id = id or "parent-1",
            cwd = cwd or workspace,
            conversation_epoch = 0,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function() end,
            },
        }
    end

    it("ignores subagent.enabled=false and max_children saturation", function()
        Config.setup({ subagent = { enabled = false, max_children = 1 } })
        Manifest.upsert("agent-busy", {
            parent_id = "parent-1",
            name = "busy",
            task_prompt = "t",
            config = {},
            status = "active",
            reported = false,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })

        local started = {}
        local errors = {}
        Subsessions.spawn_round(parent_session(), {
            loop_id = "loop-a",
            iteration = 2,
            prompt = "check deploy",
            name = "round-2",
        }, {
            on_started = function(child)
                started[#started + 1] = child
            end,
            on_error = function(err, child)
                errors[#errors + 1] = { err = err, child = child }
            end,
        })

        wait_until(function()
            return #started == 1 or #errors > 0
        end, "loop round should start")
        assert.are.equal(0, #errors)
        assert.are.equal(1, #created)
        assert.are.equal("round-child-1", started[1].id)

        local entry = Manifest.load()["round-child-1"]
        assert.is_table(entry)
        assert.are.equal("loop_round", entry.kind)
        assert.are.equal("loop-a", entry.loop_id)
        assert.are.equal(2, entry.iteration)
        assert.are.equal("parent-1", entry.parent_id)
        assert.are.equal("round-2", entry.name)
        assert.are.equal("explicit", entry.name_source)
        assert.are.equal("check deploy", entry.task_prompt)
        assert.is_true(entry.reported)
        assert.is_true(entry.agent_spawned)
        assert.is_true(entry.status == "active")
        assert.are.equal(1, entry.run_generation)
        assert.are.equal(nil, entry.worktree)
    end)

    it("uses parent cwd, borrowed worktree metadata and forced pinned config without tools/subagent flags", function()
        Config.setup({ subagent = { enabled = true, max_children = 10, default_config = "default" } })
        local parent = parent_session()
        parent.pinned_config = {
            model = { provider = "anthropic", id = "claude-test" },
            thinking_level = "high",
        }
        parent.assigned_worktree = { path = "/tmp/borrowed-worktree", name = "shared", kind = "linked" }
        parent.worktree = { path = "/tmp/parent-owned", owned = true }

        local started = {}
        Subsessions.spawn_round(parent, {
            loop_id = "loop-a",
            iteration = 1,
            prompt = "do round",
        }, {
            on_started = function(child)
                started[#started + 1] = child
            end,
        })
        wait_until(function()
            return #started == 1
        end, "loop round should start")

        local create = created[1]
        assert.is_table(create)
        assert.are.equal(workspace, create.opts.cwd)
        assert.is_nil(create.opts.subagent)
        assert.is_nil(create.opts.tools)
        assert.is_nil(create.opts.worktree)
        assert.is_table(create.opts.assigned_worktree)
        assert.are.equal("/tmp/borrowed-worktree", create.opts.assigned_worktree.path)
        assert.is_nil(create.opts.assigned_worktree.owned)

        local sent = create.session.rpc.sent
        local set_model
        for _, cmd in ipairs(sent) do
            if cmd.type == "set_model" then
                set_model = cmd
            end
        end
        assert.is_table(set_model)
        assert.are.equal("anthropic", set_model.provider)
        assert.are.equal("claude-test", set_model.modelId)
        local tl
        for _, cmd in ipairs(sent) do
            if cmd.type == "set_thinking_level" then
                tl = cmd.level
            end
        end
        assert.are.equal("high", tl)

        local entry = Manifest.load()["round-child-1"]
        assert.are.same({ provider = "anthropic", id = "claude-test" }, entry.config.model)
        assert.are.equal("high", entry.config.thinking_level)
        assert.is_nil(entry.config.tools)
    end)

    it("routes on_started/on_settled, never prompts parent, and closes after settle", function()
        local file = write_session_jsonl("round-child-1", "stop", "round final report")
        tmp_files[#tmp_files + 1] = file
        install_create({ file = file })

        local parent = parent_session()
        local parent_prompted = 0
        parent.rpc.send = function(_, cmd)
            if cmd.type == "prompt" then
                parent_prompted = parent_prompted + 1
            end
            return true
        end

        local started = {}
        local settled = {}
        Subsessions.spawn_round(parent, {
            loop_id = "loop-a",
            iteration = 3,
            prompt = "run",
        }, {
            on_started = function(child)
                started[#started + 1] = child
            end,
            on_settled = function(info)
                settled[#settled + 1] = info
            end,
        })
        wait_until(function()
            return #started == 1
        end, "loop round should start")

        assert.are.equal(0, parent_prompted)
        assert.are.equal(0, #closed_ids)

        Subsessions.on_child_settled(started[1], false)

        assert.are.equal(0, parent_prompted)
        assert.are.equal(1, #settled)
        assert.are.equal("round-child-1", settled[1].session_id)
        assert.are.equal(file, settled[1].session_file)
        assert.is_false(settled[1].aborted)
        assert.is_false(settled[1].error)
        assert.is_nil(settled[1].error_message)
        assert.are.equal("round final report", settled[1].final_text)
        assert.are.equal("completed", settled[1].status)
        assert.are.same({ "round-child-1" }, closed_ids)

        local entry = Manifest.load()["round-child-1"]
        assert.are.equal("completed", entry.status)
        assert.are.equal("round final report", entry.last_report)
        assert.is_nil(entry.last_error)
        assert.are.equal("completed", entry.status)
    end)

    it("defers closing a settled loop round while a viewer shows it", function()
        local file = write_session_jsonl("round-child-1", "stop", "viewed report")
        tmp_files[#tmp_files + 1] = file
        install_create({ file = file })
        viewer_override = "round-child-1"

        local started = {}
        local settled = {}
        Subsessions.spawn_round(parent_session(), {
            loop_id = "loop-a",
            iteration = 1,
            prompt = "run",
        }, {
            on_started = function(child)
                started[#started + 1] = child
            end,
            on_settled = function(info)
                settled[#settled + 1] = info
            end,
        })
        wait_until(function()
            return #started == 1
        end, "loop round should start")

        Subsessions.on_child_settled(started[1], false)
        assert.are.equal(1, #settled)
        assert.are.equal(0, #closed_ids)
        assert.are.equal("completed", Manifest.load()["round-child-1"].status)
    end)

    it("cancel during spawn is silent and tears down the created process", function()
        install_create({ hold_get_state = true })
        local errors = {}
        local started = {}
        local settled = {}
        local handle = Subsessions.spawn_round(parent_session(), {
            loop_id = "loop-a",
            iteration = 1,
            prompt = "run",
        }, {
            on_started = function(child)
                started[#started + 1] = child
            end,
            on_settled = function(info)
                settled[#settled + 1] = info
            end,
            on_error = function(err)
                errors[#errors + 1] = err
            end,
        })
        assert.are.equal(1, #created)
        handle.cancel("user cancelled")
        local pending = created[1].session.rpc.pending.get_state
        assert.is_function(pending)
        pending({ success = true, data = { sessionId = "round-child-1", sessionFile = created[1].file } })
        vim.wait(50)

        assert.are.equal(0, #errors)
        assert.are.equal(0, #started)
        assert.are.equal(0, #settled)
        assert.is_true(#closed_ids >= 1)
        assert.is_nil(Manifest.load()["round-child-1"])
    end)

    it("cancel after start patches interrupted, closes and stays silent", function()
        install_create()
        local errors = {}
        local started = {}
        local settled = {}
        local handle = Subsessions.spawn_round(parent_session(), {
            loop_id = "loop-a",
            iteration = 1,
            prompt = "run",
        }, {
            on_started = function(child)
                started[#started + 1] = child
            end,
            on_settled = function(info)
                settled[#settled + 1] = info
            end,
            on_error = function(err)
                errors[#errors + 1] = err
            end,
        })
        wait_until(function()
            return #started == 1
        end, "loop round should start")

        handle.cancel("user stop")
        assert.are.equal(0, #errors)
        local entry = Manifest.load()["round-child-1"]
        assert.are.equal("interrupted", entry.status)
        assert.are.same({ "round-child-1" }, closed_ids)
        assert.are.equal(0, #settled)
    end)

    it("trim_rounds keeps newest N rows and leaves JSONL files untouched", function()
        local files = {}
        for i = 1, 4 do
            local id = "round-l1-" .. i
            local path = write_session_jsonl(id, "stop", "r" .. i)
            files[id] = path
            tmp_files[#tmp_files + 1] = path
            Manifest.upsert(id, {
                parent_id = "parent-1",
                kind = "loop_round",
                loop_id = "loop-1",
                iteration = i,
                name = "r" .. i,
                task_prompt = "p",
                config = {},
                status = "completed",
                reported = true,
                created_at = "2024-01-0" .. i .. "T00:00:00Z",
                last_active_at = "2024-01-0" .. i .. "T00:00:00Z",
            })
        end
        Manifest.upsert("round-other-loop", {
            parent_id = "parent-1",
            kind = "loop_round",
            loop_id = "loop-2",
            iteration = 1,
            name = "other",
            task_prompt = "p",
            config = {},
            status = "completed",
            reported = true,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })
        Manifest.upsert("normal-child", {
            parent_id = "parent-1",
            name = "normal",
            task_prompt = "p",
            config = {},
            status = "completed",
            reported = false,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })

        local removed = Subsessions.trim_rounds(parent_session("parent-1"), "loop-1", 2)
        assert.are.equal(2, removed)
        local m = Manifest.load()
        assert.is_nil(m["round-l1-1"])
        assert.is_nil(m["round-l1-2"])
        assert.is_not_nil(m["round-l1-3"])
        assert.is_not_nil(m["round-l1-4"])
        assert.is_not_nil(m["round-other-loop"])
        assert.is_not_nil(m["normal-child"])
        for _, path in pairs(files) do
            assert.are.equal(1, vim.fn.filereadable(path), "trim must not delete transcripts")
        end

        assert.are.equal(2, Subsessions.trim_rounds(parent_session("parent-1"), "loop-1", 0))
        m = Manifest.load()
        assert.is_nil(m["round-l1-3"])
        assert.is_nil(m["round-l1-4"])
        assert.is_not_nil(m["round-other-loop"])
        assert.is_not_nil(m["normal-child"])
    end)

    it("clear_rounds removes only loop_round rows", function()
        Manifest.upsert("round-1", {
            parent_id = "parent-1",
            kind = "loop_round",
            loop_id = "loop-1",
            iteration = 1,
            name = "r1",
            task_prompt = "p",
            config = {},
            status = "completed",
            reported = true,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })
        Manifest.upsert("round-foreign", {
            parent_id = "parent-2",
            kind = "loop_round",
            loop_id = "loop-9",
            iteration = 1,
            name = "foreign",
            task_prompt = "p",
            config = {},
            status = "completed",
            reported = true,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })
        Manifest.upsert("normal-child", {
            parent_id = "parent-1",
            name = "normal",
            task_prompt = "p",
            config = {},
            status = "completed",
            reported = false,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })

        local removed = Subsessions.clear_rounds(parent_session("parent-1"))
        assert.are.equal(1, removed)
        local m = Manifest.load()
        assert.is_nil(m["round-1"])
        assert.is_not_nil(m["round-foreign"])
        assert.is_not_nil(m["normal-child"])
    end)

    it("loop_round rows are invisible to occupancy and reaper, but visible in ChildFilter", function()
        Config.setup({ subagent = { max_children = 1 } })
        Manifest.upsert("round-1", {
            parent_id = "parent-1",
            kind = "loop_round",
            loop_id = "loop-1",
            iteration = 1,
            name = "round",
            task_prompt = "p",
            config = {},
            status = "active",
            reported = true,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })
        assert.are.equal(0, Manifest.count_active_children("parent-1"))
        assert.are.equal(
            0,
            Manifest.count_alive_children("parent-1", function()
                return true
            end)
        )
        assert.are.equal(
            0,
            Manifest.spawn_occupancy("parent-1", function()
                return true
            end)
        )

        Manifest.patch("round-1", { status = "completed" })
        Sessions._register_for_test({
            id = "round-1",
            rpc = {
                is_running = function()
                    return true
                end,
                stop = function() end,
            },
        })
        local reaped = Reaper.reap_oldest_settled("parent-1", 1)
        assert.are.equal(0, reaped)
        assert.is_false(Reaper.reap("round-1"))

        local entry = Manifest.load()["round-1"]
        entry._id = "round-1"
        assert.is_true(Filter.child_visible(entry))
        assert.is_true(Filter.child_visible({
            _id = "r2",
            kind = "loop_round",
            status = "dormant",
        }))
        assert.is_false(Filter.child_visible({
            _id = "normal-dormant",
            parent_id = "parent-1",
            status = "dormant",
        }))
    end)

    it("batch reuse and message reject loop_round targets", function()
        Manifest.upsert("round-1", {
            parent_id = "parent-1",
            kind = "loop_round",
            loop_id = "loop-1",
            iteration = 1,
            name = "round",
            task_prompt = "p",
            config = {},
            status = "active",
            reported = true,
            run_generation = 1,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })
        local parent = parent_session("parent-1")

        local batch_result
        Batch.dispatch(parent, {
            items = { { target = "round-1", message = "steer" } },
        }, function(res)
            batch_result = res
        end)
        assert.is_table(batch_result)
        assert.is_truthy(batch_result.error)
        assert.is_truthy(batch_result.error:find("loop round", 1, true))
        assert.are.equal(1, Manifest.load()["round-1"].run_generation)
        assert.are.equal("active", Manifest.load()["round-1"].status)

        local msg_result
        Message.handle(parent, { target = "round-1", message = "steer" }, function(res)
            msg_result = res
        end)
        assert.is_table(msg_result)
        assert.is_truthy(msg_result.error)
        assert.is_truthy(msg_result.error:find("loop round", 1, true))
        assert.is_string(msg_result.hint)
    end)
end)
