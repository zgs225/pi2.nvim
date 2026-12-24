-- Workspace capture tests for pi.loop: the project working directory a loop is
-- started from is recorded on the loop, projected into `pi.LoopView.workspace`,
-- persisted with the record and restored with it, and never overwritten by a
-- session whose cwd moved afterwards.
--
-- Hermetic: temp base dirs via `LoopStore._set_base_dir` /
-- `LoopHistory._set_base_dir`, injected mono+wall clocks, temp cwd/session
-- files; never touches stdpath data or ~/.pi.

local Loop = require("pi.loop")
local LoopPrompt = require("pi.loop_prompt")
local LoopStore = require("pi.loop_store")
local LoopHistory = require("pi.loop_history")
local Config = require("pi.config")

local uv = vim.uv or vim.loop

local DAY_MS = 86400000
local WALL0 = 1700000000000
local MONO0 = 5000000

local now = MONO0
local wall = WALL0
local test_root
local test_cwd
local moved_cwd
local fallback_cwd
local base_dir
local history_dir
local saved_loop_cfg
local saved_agent_dir
local saved_env_agent_dir
local original_notify = package.loaded["pi.notify"]
local original_loops_ui = package.loaded["pi.ui.loops"]
local notify_log = {}

local function install_stubs()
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
    package.loaded["pi.ui.loops"] = {
        on_loop_change = function() end,
    }
end

local function restore_stubs()
    package.loaded["pi.notify"] = original_notify
    package.loaded["pi.ui.loops"] = original_loops_ui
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

---@param session table
---@return table|nil
local function persisted_record(session)
    local key = LoopStore.key_for_session(session)
    assert.is_not_nil(key)
    local path = LoopStore.path(key)
    assert.is_not_nil(path)
    local body = read_file(path)
    assert.is_not_nil(body, "expected a persisted loop record at " .. tostring(path))
    local ok, decoded = pcall(vim.json.decode, body)
    assert.is_true(ok)
    assert.is_table(decoded)
    return decoded
end

---@param opts? { cwd?: string, id?: string, session_file?: string }
---@return table
local function make_session(opts)
    opts = opts or {}
    local session = {
        id = opts.id or "sess-workspace-1",
        cwd = opts.cwd or test_cwd,
        session_file = opts.session_file or (test_root .. "/sessions/session-1.jsonl"),
        rpc_running = true,
        streaming = false,
        compacting = false,
        retrying = false,
        submissions = {},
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
        set_loop_summary = function() end,
        submit_loop_prompt = function(_, text, meta, cb)
            session.submissions[#session.submissions + 1] = { text = text, meta = meta, cb = cb }
            return true
        end,
    }
    return session
end

---@param session table
---@param overrides? table
---@return pi.Loop
local function start_loop(session, overrides)
    local opts = vim.tbl_extend("force", { prompt = "check deploy", interval = "5m" }, overrides or {})
    local loop, err = Loop.start(session, opts)
    assert.is_nil(err)
    assert.is_not_nil(loop)
    return loop
end

---@param id string
---@param overrides? table
---@return table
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

---@param loops table<string, table>
---@return table
local function make_record(loops)
    return {
        version = 1,
        saved_at = wall,
        session_file = test_root .. "/sessions/session-1.jsonl",
        session_id = "sess-workspace-1",
        cwd = test_cwd,
        loops = loops,
    }
end

describe("pi.loop workspace", function()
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
        moved_cwd = test_root .. "/elsewhere"
        fallback_cwd = test_root .. "/fallback"
        base_dir = test_root .. "/loops"
        history_dir = test_root .. "/history"
        local agent_dir = test_root .. "/agent"
        vim.fn.mkdir(test_cwd, "p")
        vim.fn.mkdir(moved_cwd, "p")
        vim.fn.mkdir(fallback_cwd, "p")
        vim.fn.mkdir(agent_dir, "p")
        vim.fn.mkdir(base_dir, "p")
        vim.fn.mkdir(history_dir, "p")
        LoopPrompt._set_agent_dir(agent_dir)
        Config.options.agent_dir = agent_dir
        LoopStore._set_base_dir(base_dir)
        LoopHistory._set_base_dir(history_dir)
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
        LoopStore._set_base_dir(nil)
        LoopHistory._set_base_dir(nil)
        restore_stubs()
        Config.options.loop = saved_loop_cfg
        Config.options.agent_dir = saved_agent_dir
        vim.env.PI_CODING_AGENT_DIR = saved_env_agent_dir
        if test_root then
            pcall(vim.fn.delete, test_root, "rf")
        end
        test_root = nil
        test_cwd = nil
        moved_cwd = nil
        fallback_cwd = nil
        base_dir = nil
        history_dir = nil
    end)

    it("records the session cwd as the loop workspace on start", function()
        local session = make_session()
        local loop = start_loop(session)
        assert.are.equal(test_cwd, loop.workspace)

        local status = assert(Loop.status(session, loop.id))
        assert.are.equal(test_cwd, status.workspace)

        session.cwd = moved_cwd
        local listed = Loop.list(session)
        assert.are.equal(1, #listed)
        assert.are.equal(test_cwd, listed[1].workspace)
        assert.are.equal(test_cwd, assert(Loop.status(session, loop.id)).workspace)
    end)

    it("omits the workspace when the session has no cwd", function()
        local session = make_session({ cwd = "", id = "sess-workspace-nocwd" })
        local loop = start_loop(session)
        assert.is_nil(loop.workspace)
        assert.is_nil(rawget(loop, "workspace"))
        assert.is_nil(assert(Loop.status(session, loop.id)).workspace)
    end)

    it("keeps the launch workspace in the projected views when the cwd moves", function()
        local session = make_session()
        local loop = start_loop(session)
        session.cwd = moved_cwd

        local view = assert(Loop.view(session, loop.id))
        assert.are.equal(test_cwd, view.workspace)

        local views = Loop.views(session)
        assert.are.equal(1, #views)
        assert.are.equal(loop.id, views[1].loop_id)
        assert.are.equal(test_cwd, views[1].workspace)
    end)

    it("persists the workspace and restores it with the record", function()
        local session = make_session()
        local loop = start_loop(session)

        local record = assert(persisted_record(session))
        local item = record.loops[loop.id]
        assert.is_table(item)
        assert.are.equal(test_cwd, item.workspace)

        local restored_session = make_session({ id = "sess-workspace-2", cwd = fallback_cwd })
        local restored, dropped, err = Loop.restore(restored_session, record, nil)
        assert.is_nil(err)
        assert.are.equal(1, restored)
        assert.are.equal(0, dropped)

        local status = assert(Loop.status(restored_session, loop.id))
        assert.are.equal(test_cwd, status.workspace)
        local view = assert(Loop.view(restored_session, loop.id))
        assert.are.equal(test_cwd, view.workspace)
    end)

    it("restores a legacy record without workspace as nil", function()
        local record = make_record({
            ["abc00001"] = make_item("abc00001"),
        })
        local session = make_session({ id = "sess-workspace-legacy", cwd = fallback_cwd })
        local restored, dropped, err = Loop.restore(session, record, nil)
        assert.is_nil(err)
        assert.are.equal(1, restored)
        assert.are.equal(0, dropped)

        local status = assert(Loop.status(session, "abc00001"))
        assert.is_nil(status.workspace)
        assert.is_nil(rawget(status, "workspace"))

        -- A legacy loop has no launch workspace, so only the enrich fallback can
        -- supply one: the session's current cwd.
        local view = assert(Loop.view(session, "abc00001"))
        assert.are.equal(fallback_cwd, view.workspace)
    end)

    it("drops a persisted loop whose workspace is not a string", function()
        local record = make_record({
            ["abc00002"] = make_item("abc00002", { workspace = 42 }),
        })
        local session = make_session({ id = "sess-workspace-invalid", cwd = fallback_cwd })
        local restored, dropped, err = Loop.restore(session, record, nil)
        assert.is_nil(err)
        assert.are.equal(0, restored)
        assert.are.equal(1, dropped)
    end)

    it("does not overwrite a recorded workspace during snapshot enrichment", function()
        local record = make_record({
            ["abc00003"] = make_item("abc00003", { workspace = test_cwd }),
        })
        local session = make_session({ id = "sess-workspace-enrich", cwd = fallback_cwd })
        local restored, dropped, err = Loop.restore(session, record, nil)
        assert.is_nil(err)
        assert.are.equal(1, restored)
        assert.are.equal(0, dropped)

        -- Restored with cwd = fallback_cwd but recorded workspace = test_cwd:
        -- the record wins in both projection paths.
        assert.are.equal(test_cwd, assert(Loop.view(session, "abc00003")).workspace)
        assert.are.equal(test_cwd, Loop.views(session)[1].workspace)
        assert.are.equal(test_cwd, Loop.status(session, "abc00003").workspace)
    end)
end)
