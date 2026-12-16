-- Closing a child that a tab is viewing must restore the parent in that tab
-- before closing the child, so the tab (and its chat) is not detached and the
-- parent's row/worktree group does not disappear from :PiSessions.
--
-- Hermetic per G14/G17/G18/G34: all paths derive from tempname(), manifest to
-- a temp file, Read.find_path and pi.worktree stubbed.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")
local Read = require("pi.subsessions.read")
local Subsessions = require("pi.subsessions")
local Sessions = require("pi.sessions.manager")
local SessionList = require("pi.ui.sessions")
local Sidebar = require("pi.ui.sidebar")
local Workspace = require("pi.ui.workspace")
local TabOrder = require("pi.sessions.tab_order")
local Chat = require("pi.ui.chat")
local Tasks = require("pi.tasks")

describe("subsessions close in viewed child tab", function()
    local manifest_tmp
    local real_manifest_path
    local real_find_path
    local initial_tab
    local saved_worktree
    local find_paths

    before_each(function()
        Config.setup({})
        initial_tab = vim.api.nvim_get_current_tabpage()
        find_paths = {}
        real_find_path = Read.find_path
        Read.find_path = function(id)
            return find_paths[id]
        end
        manifest_tmp = vim.fn.tempname() .. ".json"
        real_manifest_path = Manifest.path
        Manifest.path = function()
            return manifest_tmp
        end
        Manifest._reset()
        Sessions._reset()
        SessionList._reset()
        Sidebar._reset()
        Workspace._reset()
        TabOrder.reset()
        Tasks._reset()
        saved_worktree = package.loaded["pi.worktree"]
    end)

    after_each(function()
        if initial_tab and vim.api.nvim_tabpage_is_valid(initial_tab) then
            pcall(vim.api.nvim_set_current_tabpage, initial_tab)
            if #vim.api.nvim_list_tabpages() > 1 then
                pcall(vim.cmd, "tabonly")
            end
        end
        Read.find_path = real_find_path
        Sessions._reset()
        SessionList._reset()
        Sidebar._reset()
        Workspace._reset()
        TabOrder.reset()
        Tasks._reset()
        Manifest.path = real_manifest_path
        Manifest._reset()
        package.loaded["pi.worktree"] = saved_worktree
        Config.setup({})
        pcall(os.remove, manifest_tmp)
    end)

    ---@return table
    local function stub_chat()
        local chat = {
            _streaming = false,
            bind_agent_calls = 0,
            breadcrumb_clear_calls = 0,
            ensure_calls = {},
        }
        function chat.bind_agent()
            chat.bind_agent_calls = chat.bind_agent_calls + 1
        end
        function chat.set_cwd(cwd)
            chat.cwd = cwd
        end
        function chat.set_subsession_breadcrumb() end
        function chat.clear_subsession_breadcrumb()
            chat.breadcrumb_clear_calls = chat.breadcrumb_clear_calls + 1
        end
        function chat.clear()
            chat._streaming = false
            chat._compacting = false
            chat._retrying = false
        end
        function chat.show_loading() end
        function chat.clear_placeholder() end
        function chat.show_startup_block() end
        function chat.set_replaying() end
        function chat.ensure_shown_and_focus_prompt(_, opts)
            chat.ensure_calls[#chat.ensure_calls + 1] = opts or {}
        end
        function chat.on_error() end
        function chat.on_agent_start()
            chat._streaming = true
        end
        function chat.on_agent_end()
            chat._streaming = false
        end
        function chat.on_text_delta() end
        function chat.on_thinking_start() end
        function chat.on_thinking_delta() end
        function chat.on_thinking_end() end
        function chat.is_streaming()
            return chat._streaming == true
        end
        function chat.is_compacting()
            return chat._compacting == true
        end
        function chat.is_retrying()
            return chat._retrying == true
        end
        function chat.set_retrying(value)
            chat._retrying = value
        end
        function chat.set_compacting(value)
            chat._compacting = value
        end
        function chat.active_verb() end
        function chat.restore_busy() end
        function chat.set_status() end
        function chat.add_user_message() end
        function chat.add_vision_block() end
        function chat.add_usage() end
        function chat.on_tool_start() end
        function chat.on_tool_end() end
        function chat.on_bash_replay() end
        function chat.append_compaction_summary() end
        function chat.update_state() end
        function chat.set_model_ambiguity_for() end
        function chat.render_statusline() end
        function chat.refresh_prompt_attention() end
        function chat.dispose() end
        function chat.hide() end
        return chat
    end

    ---@return table
    local function make_rpc(running)
        local state = { running = running ~= false }
        local rpc = {
            sent = {},
            pending = {},
            stop_calls = 0,
        }
        function rpc.is_running()
            return state.running
        end
        function rpc._set_running(value)
            state.running = value
        end
        function rpc.stop()
            rpc.stop_calls = rpc.stop_calls + 1
            state.running = false
        end
        function rpc.send(_, cmd, cb)
            rpc.sent[#rpc.sent + 1] = cmd.type
            if cmd.type == "get_messages" then
                rpc.pending.get_messages = cb
            elseif cmd.type == "switch_session" then
                rpc.pending.switch_session = cb
            elseif cmd.type == "abort" then
                rpc.pending.abort = cb
            elseif cmd.type == "get_state" and cb then
                cb({ success = true, data = {} })
            elseif cmd.type == "get_commands" and cb then
                cb({ success = true, data = { commands = {} } })
            end
            return true
        end
        return rpc
    end

    ---@param rpc table
    ---@param t string
    ---@return boolean
    local function sent_type(rpc, t)
        for _, ty in ipairs(rpc.sent) do
            if ty == t then
                return true
            end
        end
        return false
    end

    ---@param rpc table
    ---@param t string
    ---@return integer
    local function sent_count(rpc, t)
        local count = 0
        for _, ty in ipairs(rpc.sent) do
            if ty == t then
                count = count + 1
            end
        end
        return count
    end

    ---@param session table
    ---@param rpc table
    ---@return table
    local function fill_session(session, rpc)
        session.rpc = rpc
        session.attention = session.attention or { pending = {} }
        session.startup_announcements = session.startup_announcements or {}
        session.system_errors = session.system_errors or {}
        session.changed_files = session.changed_files or {}
        return session
    end

    ---@param id string
    ---@param session_file string
    ---@param parent_id? string
    local function upsert_manifest(id, session_file, parent_id)
        Manifest.upsert(id, {
            parent_id = parent_id or "lineage",
            parent_epoch = 0,
            name = "worker",
            task_prompt = "t",
            config = {},
            status = "active",
            reported = false,
            session_file = session_file,
            created_at = "2024-01-01T00:00:00Z",
            last_active_at = "2024-01-01T00:00:00Z",
        })
    end

    ---@param id string
    ---@return table entry
    local function manifest_entry(id)
        local entry = Manifest.load()[id]
        assert.truthy(entry, "manifest row missing for " .. id)
        return entry
    end

    it("closes a viewed child in the same tab and restores the parent", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local base = vim.fn.tempname()
        local parent_file = vim.fn.tempname() .. ".jsonl"
        local child_file = vim.fn.tempname() .. ".jsonl"
        local parent = fill_session({
            id = "parent-id",
            session_file = parent_file,
            cwd = base .. "/wt1",
            lineage_id = "lineage-1",
        }, make_rpc())
        local child = fill_session({
            id = "child-id",
            session_file = child_file,
            parent_id = "parent-id",
            view_parent_id = "parent-id",
            cwd = base .. "/wt1",
        }, make_rpc())
        upsert_manifest("child-id", child_file, "parent-id")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        assert.is_nil(parent.attached_tab)

        assert.is_true(Subsessions.close("child-id"))

        assert.are.equal(1, child.rpc.stop_calls, "child rpc stop must run once")
        assert.is_nil(Sessions.get_by_id("child-id"), "child must leave the registry")
        local entry = manifest_entry("child-id")
        assert.are.equal("dormant", entry.status)
        assert.are.equal(child_file, entry.session_file, "manifest session_file must be preserved")
        assert.are.equal("parent-id", Sessions.get_for_tab(tab).id)
        assert.are.equal(tab, parent.attached_tab)
        assert.are.equal(1, chat.breadcrumb_clear_calls, "breadcrumb must be cleared")
        assert.is_true(sent_type(parent.rpc, "get_messages"), "parent view must be reattached")
        assert.is_false(sent_type(parent.rpc, "switch_session"))
        assert.is_false(sent_type(parent.rpc, "abort"))
        local has_parent = false
        for _, s in ipairs(Sessions.list()) do
            if s.id == "parent-id" then
                has_parent = true
            end
        end
        assert.is_true(has_parent)
    end)

    it("closing a child viewed in another tab keeps its tab, parent binding, and worktree row", function()
        local base = vim.fn.tempname()
        local wt1 = base .. "/wt1"
        local wt2 = base .. "/wt2"
        package.loaded["pi.worktree"] = {
            detect = function(dir)
                if dir == wt1 then
                    return { kind = "main", name = "wt1", path = wt1 }
                elseif dir == wt2 then
                    return { kind = "linked", name = "wt2", path = wt2 }
                end
                return nil
            end,
            status = function() end,
        }
        TabOrder.reset()

        local tab1 = vim.api.nvim_get_current_tabpage()
        local p1 = fill_session({
            id = "p1",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = wt1,
        }, make_rpc())
        local p2 = fill_session({
            id = "p2",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = wt2,
        }, make_rpc())
        local child_file = vim.fn.tempname() .. ".jsonl"
        local child = fill_session({
            id = "child-wt2",
            session_file = child_file,
            parent_id = "p2",
            view_parent_id = "p2",
            cwd = wt2,
        }, make_rpc())
        upsert_manifest("child-wt2", child_file, "p2")
        Sessions._register_for_test(p1)
        Sessions._register_for_test(p2)
        Sessions._register_for_test(child)

        local chat1 = stub_chat()
        Sessions.bind_chat(p1, chat1, tab1)
        vim.cmd("tabnew")
        local tab2 = vim.api.nvim_get_current_tabpage()
        local chat2 = stub_chat()
        Sessions.bind_chat(p2, chat2, tab2)
        Sessions.bind_chat(child, chat2, tab2)
        assert.are.equal("child-wt2", Sessions.get_for_tab(tab2).id)
        assert.is_nil(p2.attached_tab, "precondition: replacing P2 with the child view detaches P2")
        assert.are.equal(tab1, p1.attached_tab)

        vim.api.nvim_set_current_tabpage(tab1)
        local current_win = vim.api.nvim_get_current_win()

        assert.is_true(Subsessions.close("child-wt2"))

        assert.is_true(vim.api.nvim_tabpage_is_valid(tab2))
        assert.are.equal("p2", Sessions.get_for_tab(tab2).id)
        assert.are.equal(tab1, vim.api.nvim_get_current_tabpage())
        assert.are.equal(current_win, vim.api.nvim_get_current_win())
        assert.are.equal(tab2, p2.attached_tab)
        assert.is_nil(Sessions.get_by_id("child-wt2"))
        assert.are.equal(1, sent_count(p2.rpc, "get_messages"))
        assert.is_false(sent_type(p2.rpc, "switch_session"))
        assert.is_false(sent_type(p2.rpc, "abort"))
        local get_messages_cb = p2.rpc.pending.get_messages
        p2.rpc.pending.get_messages = nil
        assert.truthy(get_messages_cb, "parent view must be reattached")
        get_messages_cb({ success = true, data = { messages = {} } })
        assert.is_true(
            vim.wait(2000, function()
                return #chat2.ensure_calls >= 1
            end, 10),
            "parent reattach should complete"
        )
        assert.are.equal(false, chat2.ensure_calls[1].focus)

        local ids = {}
        for _, s in ipairs(Sessions.list()) do
            ids[s.id] = true
        end
        assert.is_true(ids["p1"] == true)
        assert.is_true(ids["p2"] == true)

        local rows = SessionList.build_rows(Sessions.list(), function()
            return 0
        end, function(s)
            return s.id
        end)
        local p2_row
        local has_wt2_group = false
        for _, row in ipairs(rows) do
            if row.session and row.session.id == "p2" then
                p2_row = row
            end
            if row.is_group and row.group_id == wt2 then
                has_wt2_group = true
            end
        end
        assert.truthy(p2_row, "P2 row must survive in :PiSessions")
        assert.are.equal(0, p2_row.depth)
        assert.is_false(p2_row.is_tree_parent)
        assert.is_true(has_wt2_group, "wt2 worktree group must not disappear")
    end)

    it("falls back to detach when the viewed child's parent is missing", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local child_file = vim.fn.tempname() .. ".jsonl"
        local child = fill_session({
            id = "child-missing-parent",
            session_file = child_file,
            parent_id = "gone-parent",
            view_parent_id = "gone-parent",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        upsert_manifest("child-missing-parent", child_file, "gone-parent")
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        local win = vim.api.nvim_get_current_win()

        local ok, err = pcall(Subsessions.close, "child-missing-parent")
        assert.is_true(ok, tostring(err))
        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-missing-parent"))
        assert.are.equal("dormant", manifest_entry("child-missing-parent").status)
        assert.is_nil(Sessions.get_for_tab(tab))
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(win, vim.api.nvim_get_current_win())
    end)

    it("falls back to detach when the viewed child's parent is not running", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local child_file = vim.fn.tempname() .. ".jsonl"
        local parent = fill_session({
            id = "stopped-parent",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc(false))
        local child = fill_session({
            id = "child-stopped-parent",
            session_file = child_file,
            parent_id = "stopped-parent",
            view_parent_id = "stopped-parent",
            cwd = parent.cwd,
        }, make_rpc())
        upsert_manifest("child-stopped-parent", child_file, "stopped-parent")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        local win = vim.api.nvim_get_current_win()

        local ok, err = pcall(Subsessions.close, "child-stopped-parent")
        assert.is_true(ok, tostring(err))
        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-stopped-parent"))
        assert.are.equal("dormant", manifest_entry("child-stopped-parent").status)
        assert.is_nil(Sessions.get_for_tab(tab))
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(win, vim.api.nvim_get_current_win())
        assert.is_false(sent_type(parent.rpc, "get_messages"))
    end)

    it("closing a non-viewed child only stops it and patches the manifest", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local child_file = vim.fn.tempname() .. ".jsonl"
        local parent = fill_session({
            id = "parent-nonview",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        local child = fill_session({
            id = "child-nonview",
            session_file = child_file,
            parent_id = "parent-nonview",
            cwd = parent.cwd,
        }, make_rpc())
        upsert_manifest("child-nonview", child_file, "parent-nonview")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(parent, chat, tab)
        chat.bind_agent_calls = 0
        chat.breadcrumb_clear_calls = 0
        for i = #parent.rpc.sent, 1, -1 do
            parent.rpc.sent[i] = nil
        end

        assert.is_true(Subsessions.close("child-nonview"))

        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-nonview"))
        assert.are.equal("dormant", manifest_entry("child-nonview").status)
        assert.are.equal(tab, parent.attached_tab)
        assert.are.equal("parent-nonview", Sessions.get_for_tab(tab).id)
        assert.are.equal(0, chat.bind_agent_calls, "parent must not be rebound")
        assert.are.equal(0, chat.breadcrumb_clear_calls, "parent view must not be reattached")
        assert.is_false(sent_type(parent.rpc, "get_messages"))
        assert.is_false(sent_type(parent.rpc, "switch_session"))
    end)

    it("Sessions.stop in a child view stops the child and rebinds the parent", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local parent = fill_session({
            id = "parent-stop",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        local child = fill_session({
            id = "child-stop",
            session_file = vim.fn.tempname() .. ".jsonl",
            parent_id = "parent-stop",
            view_parent_id = "parent-stop",
            cwd = parent.cwd,
        }, make_rpc())
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        local win = vim.api.nvim_get_current_win()

        Sessions.stop()

        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-stop"))
        assert.are.equal("parent-stop", Sessions.get_for_tab(tab).id)
        assert.are.equal(0, parent.rpc.stop_calls, "parent rpc must not be stopped")
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(win, vim.api.nvim_get_current_win())
    end)

    it("Sessions.stop falls back to detach when the parent cannot be restored", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local child = fill_session({
            id = "child-stop-fallback",
            session_file = vim.fn.tempname() .. ".jsonl",
            parent_id = "gone-parent",
            view_parent_id = "gone-parent",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        local win = vim.api.nvim_get_current_win()

        Sessions.stop()

        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-stop-fallback"))
        assert.is_nil(Sessions.get_for_tab(tab))
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(win, vim.api.nvim_get_current_win())
    end)

    it("falls back to detach when the viewed child has no chat, leaving the parent's other tab intact", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local parent = fill_session({
            id = "parent-no-child-chat",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        local child_file = vim.fn.tempname() .. ".jsonl"
        local child = fill_session({
            id = "child-no-chat",
            session_file = child_file,
            parent_id = "parent-no-child-chat",
            view_parent_id = "parent-no-child-chat",
            cwd = parent.cwd,
        }, make_rpc())
        upsert_manifest("child-no-chat", child_file, "parent-no-child-chat")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)

        vim.cmd("tabnew")
        local tab_other = vim.api.nvim_get_current_tabpage()
        local parent_chat = stub_chat()
        Sessions.bind_chat(parent, parent_chat, tab_other)
        local parent_bind_calls = parent_chat.bind_agent_calls
        vim.api.nvim_set_current_tabpage(tab)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        child.chat = nil
        for i = #parent.rpc.sent, 1, -1 do
            parent.rpc.sent[i] = nil
        end
        local win = vim.api.nvim_get_current_win()

        local ok, err = pcall(Subsessions.close, "child-no-chat")
        assert.is_true(ok, tostring(err))
        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-no-chat"))
        assert.are.equal("dormant", manifest_entry("child-no-chat").status)
        assert.is_nil(Sessions.get_for_tab(tab))
        assert.are.equal(tab_other, parent.attached_tab)
        assert.are.equal("parent-no-child-chat", Sessions.get_for_tab(tab_other).id)
        assert.are.equal(parent_bind_calls, parent_chat.bind_agent_calls)
        assert.are.equal(0, parent_chat.breadcrumb_clear_calls)
        assert.is_false(sent_type(parent.rpc, "get_messages"))
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(win, vim.api.nvim_get_current_win())
    end)

    it("falls back to detach when the parent is already attached to another tab", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local parent = fill_session({
            id = "parent-other-tab",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        local child_file = vim.fn.tempname() .. ".jsonl"
        local child = fill_session({
            id = "child-parent-other-tab",
            session_file = child_file,
            parent_id = "parent-other-tab",
            view_parent_id = "parent-other-tab",
            cwd = parent.cwd,
        }, make_rpc())
        upsert_manifest("child-parent-other-tab", child_file, "parent-other-tab")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)

        vim.cmd("tabnew")
        local tab_other = vim.api.nvim_get_current_tabpage()
        local parent_chat = stub_chat()
        Sessions.bind_chat(parent, parent_chat, tab_other)
        local parent_bind_calls = parent_chat.bind_agent_calls
        vim.api.nvim_set_current_tabpage(tab)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        for i = #parent.rpc.sent, 1, -1 do
            parent.rpc.sent[i] = nil
        end
        local win = vim.api.nvim_get_current_win()

        local ok, err = pcall(Subsessions.close, "child-parent-other-tab")
        assert.is_true(ok, tostring(err))
        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-parent-other-tab"))
        assert.are.equal("dormant", manifest_entry("child-parent-other-tab").status)
        assert.is_nil(Sessions.get_for_tab(tab))
        assert.are.equal(tab_other, parent.attached_tab)
        assert.are.equal("parent-other-tab", Sessions.get_for_tab(tab_other).id)
        assert.are.equal(parent_bind_calls, parent_chat.bind_agent_calls)
        assert.are.equal(0, parent_chat.breadcrumb_clear_calls)
        assert.is_false(sent_type(parent.rpc, "get_messages"))
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(win, vim.api.nvim_get_current_win())
    end)

    it("closing an already-detached child does not reattach the parent again", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local parent = fill_session({
            id = "parent-detached-child",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        local child_file = vim.fn.tempname() .. ".jsonl"
        local child = fill_session({
            id = "child-already-detached",
            session_file = child_file,
            parent_id = "parent-detached-child",
            view_parent_id = "parent-detached-child",
            cwd = parent.cwd,
        }, make_rpc())
        upsert_manifest("child-already-detached", child_file, "parent-detached-child")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        Sessions.bind_chat(parent, chat, tab)
        assert.is_nil(child.attached_tab, "precondition: binding the parent detached the child")
        local parent_bind_calls = chat.bind_agent_calls
        for i = #parent.rpc.sent, 1, -1 do
            parent.rpc.sent[i] = nil
        end

        assert.is_true(Subsessions.close("child-already-detached"))

        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-already-detached"))
        assert.are.equal("dormant", manifest_entry("child-already-detached").status)
        assert.are.equal("parent-detached-child", Sessions.get_for_tab(tab).id)
        assert.are.equal(tab, parent.attached_tab)
        assert.are.equal(parent_bind_calls, chat.bind_agent_calls, "parent must not be rebound")
        assert.are.equal(0, chat.breadcrumb_clear_calls)
        assert.are.equal(0, sent_count(parent.rpc, "get_messages"))
        assert.is_false(sent_type(parent.rpc, "switch_session"))
        assert.is_false(sent_type(parent.rpc, "abort"))
    end)

    it("Chat.show skips the layout for a hidden background tab with focus=false", function()
        local tab = vim.api.nvim_get_current_tabpage()
        vim.cmd("tabnew")
        local tab_other = vim.api.nvim_get_current_tabpage()
        vim.api.nvim_set_current_tabpage(tab)
        local layout_show_calls = 0
        local focus_calls = 0
        local refresh_calls = 0
        local obj = {
            _tab = tab_other,
            _layout = {
                show = function()
                    layout_show_calls = layout_show_calls + 1
                    return true
                end,
            },
            is_visible = function()
                return false
            end,
            refresh_prompt_attention = function()
                refresh_calls = refresh_calls + 1
            end,
            _prompt = {
                focus = function()
                    focus_calls = focus_calls + 1
                end,
            },
        }

        Chat.show(obj, { focus = false })

        assert.are.equal(0, layout_show_calls)
        assert.are.equal(0, focus_calls)
        assert.are.equal(1, refresh_calls)
    end)

    it("closing a viewed child removes its tasks and keeps the parent's tasks", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local parent = fill_session({
            id = "parent-tasks",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        local child_file = vim.fn.tempname() .. ".jsonl"
        local child = fill_session({
            id = "child-tasks",
            session_file = child_file,
            parent_id = "parent-tasks",
            view_parent_id = "parent-tasks",
            cwd = parent.cwd,
        }, make_rpc())
        upsert_manifest("child-tasks", child_file, "parent-tasks")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)

        local now = os.time() * 1000
        assert.is_true(Tasks.handle_event({
            type = "pi2_bg_task",
            timestamp = now,
            details = { kind = "started", taskId = "task-child", command = "echo child" },
        }, "child-tasks", tab))
        assert.is_true(Tasks.handle_event({
            type = "pi2_bg_task",
            timestamp = now,
            details = { kind = "started", taskId = "task-parent", command = "echo parent" },
        }, "parent-tasks", tab))
        assert.truthy(Tasks.get("task-child"))
        assert.truthy(Tasks.get("task-parent"))

        assert.is_true(Subsessions.close("child-tasks"))

        assert.is_nil(Tasks.get("task-child"), "closed child's tasks must be removed")
        local parent_task = Tasks.get("task-parent")
        assert.truthy(parent_task, "parent's tasks must survive")
        assert.are.equal("parent-tasks", parent_task.session_id)
    end)

    it("Sessions.stop in a child view leaves the manifest row active", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local parent = fill_session({
            id = "parent-stop-manifest",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = vim.fn.tempname() .. "/wt",
        }, make_rpc())
        local child_file = vim.fn.tempname() .. ".jsonl"
        local child = fill_session({
            id = "child-stop-manifest",
            session_file = child_file,
            parent_id = "parent-stop-manifest",
            view_parent_id = "parent-stop-manifest",
            cwd = parent.cwd,
        }, make_rpc())
        upsert_manifest("child-stop-manifest", child_file, "parent-stop-manifest")
        Sessions._register_for_test(parent)
        Sessions._register_for_test(child)
        local chat = stub_chat()
        Sessions.bind_chat(child, chat, tab)
        local win = vim.api.nvim_get_current_win()

        Sessions.stop()

        local entry = manifest_entry("child-stop-manifest")
        assert.are.equal("active", entry.status, "stop must not patch the manifest status")
        assert.are.equal(child_file, entry.session_file)
        assert.are.equal(1, child.rpc.stop_calls)
        assert.is_nil(Sessions.get_by_id("child-stop-manifest"))
        assert.are.equal("parent-stop-manifest", Sessions.get_for_tab(tab).id)
        assert.are.equal(tab, parent.attached_tab)
        assert.are.equal(0, parent.rpc.stop_calls)
        assert.is_true(sent_type(parent.rpc, "get_messages"))
        assert.is_false(sent_type(parent.rpc, "switch_session"))
        assert.are.equal(tab, vim.api.nvim_get_current_tabpage())
        assert.are.equal(win, vim.api.nvim_get_current_win())
    end)

    it("Sessions.reattach_view forwards focus=false to ensure_shown_and_focus_prompt", function()
        local base = vim.fn.tempname()
        local parent = fill_session({
            id = "parent-focus",
            session_file = vim.fn.tempname() .. ".jsonl",
            cwd = base .. "/wt",
        }, make_rpc())
        local chat = stub_chat()
        parent.chat = chat
        local done = false
        local cb_ok

        Sessions.reattach_view(parent, function(ok)
            cb_ok = ok
            done = true
        end, { focus = false })

        assert.truthy(parent.rpc.pending.get_messages, "reattach must request messages")
        local cb = parent.rpc.pending.get_messages
        parent.rpc.pending.get_messages = nil
        cb({ success = true, data = { messages = {} } })
        assert.is_true(
            vim.wait(2000, function()
                return done and #chat.ensure_calls >= 1
            end, 10),
            "reattach_view should complete"
        )
        assert.is_true(cb_ok)
        assert.are.equal(false, chat.ensure_calls[1].focus)
    end)

    it("Chat.ensure_shown_and_focus_prompt does not focus the prompt when focus=false", function()
        local focus_calls = 0
        local fake_chat = {
            show_opts = nil,
            show = function(self, opts)
                self.show_opts = opts
            end,
            _prompt = {
                focus = function()
                    focus_calls = focus_calls + 1
                end,
            },
        }
        Chat.ensure_shown_and_focus_prompt(fake_chat, { focus = false })
        -- Let any erroneous scheduled focus run.
        vim.wait(50, function()
            return false
        end)
        assert.are.equal(0, focus_calls)
        assert.are.equal(false, fake_chat.show_opts.focus)

        Chat.ensure_shown_and_focus_prompt(fake_chat, { focus = true })
        assert.is_true(
            vim.wait(1000, function()
                return focus_calls == 1
            end, 10),
            "focus=true should still focus"
        )
    end)
end)
