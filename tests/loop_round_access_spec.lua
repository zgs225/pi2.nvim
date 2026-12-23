-- Loop-round access safety: loop_round rows are read-only transcript records.
-- They can be viewed, but never switched to, revived, bound or promoted.
--
-- Hermetic: Config.options.agent_dir points at a temp tree, all manifests and
-- transcripts live under tmp_root, and no real pi data or backend is touched.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")
local Subsessions = require("pi.subsessions")
local Sessions = require("pi.sessions.manager")
local Viewer = require("pi.ui.subsession_viewer")
local Notify = require("pi.notify")
local Dialog = require("pi.ui.dialog")
local SessionList = require("pi.ui.sessions")

Config.setup({})

---@param ms? integer
local function pump(ms)
    vim.wait(ms or 50, function()
        return false
    end, 10)
end

---@param path string
---@param text string
local function write_transcript(path, text)
    local f = assert(io.open(path, "w"))
    f:write(vim.json.encode({ type = "message", message = { role = "user", content = "run the round" } }) .. "\n")
    f:write(vim.json.encode({
        type = "message",
        message = { role = "assistant", content = { { type = "text", text = text } } },
    }) .. "\n")
    f:close()
end

---@param id string
---@param workspace string
---@param opts? table
local function upsert_loop_round(id, workspace, opts)
    local row = vim.tbl_extend("force", {
        parent_id = "parent-1",
        kind = "loop_round",
        loop_id = "loop-a",
        iteration = 1,
        name = "Round Row",
        task_prompt = "run",
        config = {},
        status = "completed",
        reported = true,
        created_at = "2024-01-01T00:00:00Z",
        last_active_at = "2024-01-01T00:00:00Z",
    }, opts or {})
    Manifest.upsert(id, row, workspace)
end

---@param buf integer
---@return table?
local function find_cr(buf)
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
        if map.lhs == "<CR>" then
            return map
        end
    end
    return nil
end

---@param buf integer
local function press_cr(buf)
    local cr = find_cr(buf)
    assert.is_not_nil(cr)
    cr.callback()
end

describe("loop round access safety", function()
    local tmp_root
    local workspace
    local orig
    local create_calls
    local reserve_calls
    local patch_calls

    before_each(function()
        tmp_root = vim.fn.tempname() .. "-loop-access"
        workspace = tmp_root .. "/workspace"
        vim.fn.mkdir(workspace, "p")
        Config.setup({})
        Config.options.agent_dir = tmp_root .. "/agent"
        Config.options.assistant_render = "classic"
        Manifest._reset()
        Sessions._reset()
        SessionList._reset()
        create_calls = 0
        reserve_calls = 0
        patch_calls = 0
        orig = {
            switch_to = Subsessions.switch_to,
            revive = Subsessions.revive,
            bind_and_load = Subsessions._bind_and_load,
            bind_chat = Sessions.bind_chat,
            get_for_tab = Sessions.get_for_tab,
            create_detached = Sessions.create_detached,
            try_reserve_spawn = Manifest.try_reserve_spawn,
            patch = Manifest.patch,
            children_of = Manifest.children_of,
            lineage_for_session = Manifest.lineage_for_session,
            get = Sessions.get,
            select = Dialog.select,
            warn = Notify.warn,
            info = Notify.info,
            error = Notify.error,
        }
    end)

    after_each(function()
        pcall(Viewer.close)
        Subsessions.switch_to = orig.switch_to
        Subsessions.revive = orig.revive
        Subsessions._bind_and_load = orig.bind_and_load
        Sessions.bind_chat = orig.bind_chat
        Sessions.get_for_tab = orig.get_for_tab
        Sessions.create_detached = orig.create_detached
        Manifest.try_reserve_spawn = orig.try_reserve_spawn
        Manifest.patch = orig.patch
        Manifest.children_of = orig.children_of
        Manifest.lineage_for_session = orig.lineage_for_session
        Sessions.get = orig.get
        Dialog.select = orig.select
        Notify.warn = orig.warn
        Notify.info = orig.info
        Notify.error = orig.error
        Manifest._reset()
        Sessions._reset()
        SessionList._reset()
        Config.setup({})
        if tmp_root and vim.fn.isdirectory(tmp_root) == 1 then
            vim.fn.delete(tmp_root, "rf")
        end
    end)

    it("refuses to revive a loop_round without reserving, spawning or patching", function()
        local id = "round-revive-1"
        upsert_loop_round(id, workspace, { status = "completed", run_generation = 3 })
        local file = tmp_root .. "/revive.jsonl"
        write_transcript(file, "should never replay")
        Manifest.patch(id, { session_file = file }, workspace)
        patch_calls = 0

        Sessions.create_detached = function()
            create_calls = create_calls + 1
            return nil
        end
        Manifest.try_reserve_spawn = function()
            reserve_calls = reserve_calls + 1
            return true
        end
        Manifest.patch = function()
            patch_calls = patch_calls + 1
        end

        local got_session, got_err
        Subsessions.revive(id, function(session, err)
            got_session = session
            got_err = err
        end)

        assert.is_nil(got_session)
        assert.is_string(got_err)
        assert.is_truthy(got_err:find("read-only", 1, true))
        assert.is_truthy(got_err:find("revive", 1, true))
        assert.are.equal(0, create_calls)
        assert.are.equal(0, reserve_calls)
        assert.are.equal(0, patch_calls)

        Manifest.patch = orig.patch
        local entry = Manifest.load(workspace)[id]
        assert.are.equal("completed", entry.status)
        assert.are.equal(3, entry.run_generation)
    end)

    it("refuses switch_to for a dormant loop_round without reviving or binding", function()
        local id = "round-switch-dormant"
        upsert_loop_round(id, workspace, { status = "dormant" })
        Subsessions.revive = function()
            error("revive must not run for a loop_round")
        end
        Sessions.bind_chat = function()
            error("bind_chat must not run for a loop_round")
        end

        local ok, err
        Subsessions.switch_to(id, function(callback_ok, callback_err)
            ok = callback_ok
            err = callback_err
        end, { cwd = workspace })

        assert.is_false(ok)
        assert.is_string(err)
        assert.is_truthy(err:find("read-only", 1, true))
        assert.is_truthy(err:find("viewer", 1, true))
        assert.are.equal(0, create_calls)
    end)

    it("refuses switch_to for a live loop_round without binding it to the tab", function()
        local id = "round-switch-live"
        upsert_loop_round(id, workspace, { status = "active" })
        Sessions._register_for_test({
            id = id,
            cwd = workspace,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function()
                    return true
                end,
                stop = function() end,
            },
        })
        local fake_current = { id = "parent-1", cwd = workspace, chat = {} }
        Sessions.get_for_tab = function()
            return fake_current
        end
        Sessions.bind_chat = function()
            error("a live loop_round must never bind to the tab")
        end
        Subsessions.revive = function()
            error("revive must not run for a live loop_round")
        end
        Subsessions._bind_and_load = function()
            error("a live loop_round must never be loaded as a sub-session")
        end

        local ok, err
        Subsessions.switch_to(id, function(callback_ok, callback_err)
            ok = callback_ok
            err = callback_err
        end)

        assert.is_false(ok)
        assert.is_string(err)
        assert.is_truthy(err:find("read-only", 1, true))
        assert.is_truthy(err:find("viewer", 1, true))
    end)

    it("keeps normal sub-agent switch_to behavior", function()
        local id = "normal-child-switch"
        Manifest.upsert(id, {
            parent_id = "parent-1",
            name = "Normal Worker",
            task_prompt = "t",
            config = {},
            status = "active",
            reported = false,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        }, workspace)
        local child = {
            id = id,
            cwd = workspace,
            rpc = {
                is_running = function()
                    return true
                end,
                stop = function() end,
            },
        }
        Sessions._register_for_test(child)
        Sessions.get_for_tab = function()
            return { id = "parent-1", cwd = workspace, chat = {} }
        end
        local bound_child
        Subsessions._bind_and_load = function(_, target, _, _, callback)
            bound_child = target
            callback(true)
        end
        Subsessions.revive = function()
            error("a live normal child must not be revived on switch_to")
        end

        local ok, err
        Subsessions.switch_to(id, function(callback_ok, callback_err)
            ok = callback_ok
            err = callback_err
        end, { cwd = workspace })

        assert.is_true(ok)
        assert.is_nil(err)
        assert.are.equal(child, bound_child)
    end)

    it("excludes loop_round rows from the :PiSubSwitch picker", function()
        local parent = { id = "parent-1", cwd = workspace }
        Sessions.get = function()
            return parent
        end
        Manifest.lineage_for_session = function()
            return "parent-1"
        end
        Manifest.children_of = function()
            return {
                { _id = "round-1", kind = "loop_round", name = "Round One", status = "completed" },
                { _id = "child-1", name = "Normal Worker", status = "active", parent_id = "parent-1" },
            }
        end
        local seen_opts
        Dialog.select = function(opts, callback)
            seen_opts = opts
            callback(nil)
        end

        Subsessions.sub_switch()

        assert.is_table(seen_opts)
        assert.are.same({ "Normal Worker · active" }, seen_opts.options)
    end)

    it("keeps viewer <CR> read-only for /PiSubView loop_round rows", function()
        local id = "round-viewer-1"
        local file = tmp_root .. "/viewer-round.jsonl"
        write_transcript(file, "round viewer answer")
        upsert_loop_round(id, workspace, { name = "Viewer Round", session_file = file })

        local switched = 0
        local revived = 0
        local infos = {}
        Subsessions.switch_to = function()
            switched = switched + 1
        end
        Subsessions.revive = function()
            revived = revived + 1
        end
        Notify.info = function(msg)
            infos[#infos + 1] = msg
        end

        Viewer.open(id, { cwd = workspace })
        assert.is_true(Viewer.is_open())
        assert.are.equal(id, Viewer.viewed_child_id())
        local win = Viewer._win()
        local cfg = vim.api.nvim_win_get_config(win)
        assert.are.equal(" read-only · Viewer Round · R1 ", cfg.title[1][1])

        pump(100)
        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("round viewer answer", 1, true))

        press_cr(buf)
        pump(20)

        assert.are.equal(0, switched)
        assert.are.equal(0, revived)
        assert.are.equal(1, #infos)
        assert.is_truthy(infos[1]:find("read-only", 1, true))
        assert.is_true(Viewer.is_open())
        assert.is_true(vim.api.nvim_win_is_valid(win))
    end)

    it("still promotes a normal sub-agent on viewer <CR>", function()
        local id = "normal-child-viewer"
        local file = tmp_root .. "/normal-viewer.jsonl"
        write_transcript(file, "normal worker answer")
        Manifest.upsert(id, {
            parent_id = "parent-1",
            name = "Normal Viewer Worker",
            task_prompt = "t",
            config = {},
            status = "dormant",
            reported = false,
            session_file = file,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        }, workspace)

        local switched_child
        Subsessions.switch_to = function(target, callback)
            switched_child = target
            if callback then
                callback(true)
            end
        end

        Viewer.open(id, { cwd = workspace })
        assert.is_true(Viewer.is_open())
        local buf = Viewer._history():buf()
        pump(80)
        press_cr(buf)

        assert.are.equal(id, switched_child)
        assert.is_false(Viewer.is_open())
    end)

    it("opens a trimmed loop_round via open_round without a manifest row, read-only", function()
        local file = tmp_root .. "/trimmed-round.jsonl"
        write_transcript(file, "trimmed round assistant answer")
        assert.is_nil(Manifest.load(workspace)["round-trimmed-4"])

        local round = {
            loop_id = "loop-trim",
            iteration = 4,
            title = "Deploy watch",
            status = "completed",
            round_session_id = "round-trimmed-4",
            round_session_file = file,
            workspace = workspace,
            model = { provider = "anthropic", id = "claude-loop" },
            thinking_level = "high",
        }

        local switched = 0
        local revived = 0
        local infos = {}
        Subsessions.switch_to = function()
            switched = switched + 1
        end
        Subsessions.revive = function()
            revived = revived + 1
        end
        Notify.info = function(msg)
            infos[#infos + 1] = msg
        end

        Viewer.open_round(round)
        assert.is_true(Viewer.is_open())
        assert.are.equal("round-trimmed-4", Viewer.viewed_child_id())

        local win = Viewer._win()
        local cfg = vim.api.nvim_win_get_config(win)
        assert.are.equal(" read-only · Deploy watch · R4 ", cfg.title[1][1])
        local status = Viewer._status()
        assert.are.equal("claude-loop", status.model_id)
        assert.are.equal("anthropic", status.model_provider)
        assert.are.equal("high", status.thinking_level)

        pump(100)
        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("trimmed round assistant answer", 1, true))

        -- No manifest row: the read-only branch must still win over the
        -- non-child "jump to tab" branch.
        press_cr(buf)
        pump(20)
        assert.are.equal(0, switched)
        assert.are.equal(0, revived)
        assert.are.equal(1, #infos)
        assert.is_truthy(infos[1]:find("read-only", 1, true))
        assert.is_true(Viewer.is_open())
        assert.is_true(vim.api.nvim_win_is_valid(win))
    end)

    it("open_round supports id/session_file compatibility and fallback title", function()
        local file = tmp_root .. "/compat-round.jsonl"
        write_transcript(file, "compat round answer")
        local round = {
            id = "round-compat-2",
            loop_id = "loop-xyz",
            iteration = 2,
            status = "failed",
            session_file = file,
            workspace = workspace,
        }

        Viewer.open_round(round)
        assert.is_true(Viewer.is_open())
        assert.are.equal("round-compat-2", Viewer.viewed_child_id())
        local cfg = vim.api.nvim_win_get_config(Viewer._win())
        assert.are.equal(" read-only · loop loop-xyz · R2 ", cfg.title[1][1])

        pump(100)
        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("compat round answer", 1, true))
        Viewer.close()
    end)

    it("honors manifest row precedence over the round descriptor", function()
        local manifest_file = tmp_root .. "/manifest-wins.jsonl"
        local round_file = tmp_root .. "/round-loses.jsonl"
        write_transcript(manifest_file, "manifest transcript text")
        write_transcript(round_file, "round transcript text")
        upsert_loop_round("round-prec-1", workspace, {
            name = "Manifest Round",
            iteration = 8,
            session_file = manifest_file,
        })
        local round = {
            loop_id = "loop-prec",
            iteration = 8,
            title = "Descriptor Title",
            round_session_id = "round-prec-1",
            round_session_file = round_file,
            workspace = workspace,
        }

        Viewer.open_round(round)
        assert.is_true(Viewer.is_open())
        local cfg = vim.api.nvim_win_get_config(Viewer._win())
        assert.are.equal(" read-only · Manifest Round · R8 ", cfg.title[1][1])
        pump(100)
        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("manifest transcript text", 1, true))
        assert.is_nil(text:find("round transcript text", 1, true))
        assert.is_nil(text:find("Descriptor Title", 1, true))
        Viewer.close()
    end)

    it("opens a projected LoopViewRound descriptor read-only with metadata and safe keys", function()
        local file = tmp_root .. "/projected-round.jsonl"
        write_transcript(file, "projected projected round answer")
        assert.is_nil(Manifest.load(workspace)["round-proj-7"])

        local round = {
            loop_id = "loop-proj",
            iteration = 7,
            title = "Nightly check",
            status = "completed",
            status_label = "finished",
            session_id = "round-proj-7",
            session_file = file,
            workspace = workspace,
            model = "anthropic/claude-loop",
            thinking_level = "high",
            can_open = true,
            duration_ms = 12000,
        }

        local switched, revived, spawned = 0, 0, 0
        local infos = {}
        Subsessions.switch_to = function()
            switched = switched + 1
        end
        Subsessions.revive = function()
            revived = revived + 1
        end
        Sessions.create_detached = function()
            spawned = spawned + 1
            return nil
        end
        Notify.info = function(msg)
            infos[#infos + 1] = msg
        end

        Viewer.open_round(round)
        assert.is_true(Viewer.is_open())
        assert.are.equal("round-proj-7", Viewer.viewed_child_id())
        local cfg = vim.api.nvim_win_get_config(Viewer._win())
        assert.are.equal(" read-only · Nightly check · R7 ", cfg.title[1][1])
        local status = Viewer._status()
        assert.is_true(status.read_only)
        assert.are.equal(7, status.round_iteration)
        assert.are.equal("loop-proj", status.loop_id)
        assert.are.equal("anthropic/claude-loop", status.model_id)
        assert.are.equal("high", status.thinking_level)
        local footer = ""
        for _, chunk in ipairs(cfg.footer or {}) do
            footer = footer .. chunk[1]
        end
        assert.is_truthy(footer:find("anthropic/claude-loop", 1, true), footer)
        assert.is_truthy(footer:find("high", 1, true), footer)

        pump(100)
        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("projected projected round answer", 1, true))

        press_cr(buf)
        pump(20)
        assert.are.equal(0, switched)
        assert.are.equal(0, revived)
        assert.are.equal(0, spawned)
        assert.is_true(Viewer.is_open())
        assert.is_truthy(infos[1]:find("read-only", 1, true))

        -- A minimal descriptor with no config fields omits the footer rather
        -- than rendering empty/double separators, and closing only closes.
        local bare_file = tmp_root .. "/bare-round.jsonl"
        write_transcript(bare_file, "bare round answer")
        Viewer.close()
        Viewer.open_round({
            loop_id = "loop-bare",
            iteration = 3,
            title = "Bare task",
            session_id = "round-bare-3",
            session_file = bare_file,
            workspace = workspace,
        })
        assert.is_true(Viewer.is_open())
        local bare_cfg = vim.api.nvim_win_get_config(Viewer._win())
        assert.are.equal(" read-only · Bare task · R3 ", bare_cfg.title[1][1])
        assert.is_nil(bare_cfg.footer)
        local bare_status = Viewer._status()
        assert.is_nil(bare_status.model_id)
        assert.is_nil(bare_status.thinking_level)
        assert.is_true(bare_status.read_only)
        local bare_buf = Viewer._history():buf()
        local q_callback
        for _, map in ipairs(vim.api.nvim_buf_get_keymap(bare_buf, "n")) do
            if map.lhs == "q" then
                q_callback = map.callback
                break
            end
        end
        assert.is_function(q_callback)
        q_callback()
        assert.is_false(Viewer.is_open())
        assert.are.equal(0, switched)
        assert.are.equal(0, revived)
        assert.are.equal(0, spawned)
    end)

    it("opens opts.session_file when no manifest row exists", function()
        local file = tmp_root .. "/direct-session-file.jsonl"
        write_transcript(file, "direct file answer")
        assert.is_nil(Manifest.load(workspace)["missing-direct-id"])

        Viewer.open("missing-direct-id", {
            cwd = workspace,
            session_file = file,
            name = "Direct File",
        })
        assert.is_true(Viewer.is_open())
        assert.are.equal("missing-direct-id", Viewer.viewed_child_id())
        local cfg = vim.api.nvim_win_get_config(Viewer._win())
        assert.are.equal(" Direct File ", cfg.title[1][1])
        pump(100)
        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("direct file answer", 1, true))
        Viewer.close()
    end)
end)
