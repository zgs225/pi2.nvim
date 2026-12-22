-- :PiResume picker interactions — layered UI over the same opening logic.
--
-- With telescope installed the resume list gets a purpose-built picker:
-- <CR>/o open in the current tab, t/<C-t> open in a new tab, <C-x> delete,
-- plus a fixed key-hint title. Without telescope it falls back to the
-- generic vim.ui.select flow (unchanged behavior); there the snacks backend
-- customization additionally maps <C-t>. Opening a conversation that is
-- still live in another tab asks for confirmation first (two processes would
-- write one session file).
--
-- These specs drive the session manager against a stubbed Rpc with canned
-- responses — no real pi process, no real telescope (a fake module tree is
-- injected into package.loaded for the telescope-branch specs).

-- Hermetic agent dir (G17), before any pi module require.
local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local Rpc = require("pi.rpc")
local Sessions = require("pi.sessions.manager")
local History = require("pi.sessions.history")
local HistoryCache = require("pi.sessions.history_cache")
local Worktree = require("pi.worktree")
local Pi = require("pi")

Config.setup({})
Pi.setup({})

local T_TARGET = "/tmp/pi-resume-spec/target.jsonl"
local T_OTHER = "/tmp/pi-resume-spec/other.jsonl"

--- Fabricated history listing (history.list scans disk; stubbed here).
local fake_sessions_list

local real_rpc = { start = Rpc.start, stop = Rpc.stop, send = Rpc.send }
local real_history_list = History.list
local real_history_list_fast = History.list_fast
local real_notify = vim.notify
local real_select = vim.ui.select
-- The resume picker's partition titles come from `Worktree.detect` and its
-- multi-checkout collection from `Worktree.list`; both are stubbed so a spec
-- never spawns git or depends on this checkout's own `.worktrees` directory.
local real_worktree = {
    detect = Worktree.detect,
    list = Worktree.list,
    snapshot_worktrees = Worktree.snapshot_worktrees,
}

--- Commands sent through the stub, in order.
local sent = {}
--- type -> fun(cmd): pi.RpcEvent; nil responder = never answered.
local responders = {}
--- vim.notify spy records.
local notes = {}
--- vim.ui.select spy: calls in order plus a one-shot answer() for the
--- most recent picker.
local select_spy

local function install_stub()
    sent = {}
    responders = {}
    notes = {}
    select_spy = { calls = {}, pending = nil }

    Rpc.start = function(self)
        self._job_id = 999
        return true
    end
    Rpc.stop = function(self)
        self._job_id = nil
        self._pending = {}
    end
    Rpc.send = function(self, cmd, callback)
        if not self._job_id then
            return false
        end
        if not cmd.id then
            cmd.id = self._tab .. ":" .. self._req_id
            self._req_id = self._req_id + 1
        end
        sent[#sent + 1] = vim.deepcopy(cmd)
        local responder = responders[cmd.type]
        if callback and responder then
            local res = responder(cmd)
            vim.schedule(function()
                callback(res)
            end)
        end
        return true
    end

    vim.notify = function(msg, level)
        notes[#notes + 1] = { msg = msg, level = level }
    end

    vim.ui.select = function(items, opts, on_choice)
        select_spy.calls[#select_spy.calls + 1] = { items = items, opts = opts, on_choice = on_choice }
        select_spy.pending = on_choice
    end

    Worktree.detect = function()
        return nil
    end
    Worktree.list = function(_, callback)
        callback(nil, nil)
    end
    Worktree.snapshot_worktrees = function()
        return {}
    end

    responders.get_commands = function()
        return { type = "response", success = true, data = { commands = {} } }
    end
    responders.get_state = function()
        return {
            type = "response",
            success = true,
            data = { model = { provider = "test", id = "m" }, autoCompactionEnabled = false, sessionFile = T_OTHER },
        }
    end
    responders.switch_session = function(_cmd)
        return { type = "response", success = true, data = { cancelled = false } }
    end
    responders.get_messages = function()
        return {
            type = "response",
            success = true,
            data = {
                messages = {
                    { role = "user", content = "original ask" },
                    { role = "assistant", content = "original answer" },
                },
            },
        }
    end
end

--- Drop into a pristine single-tab state; sweep stale sessions afterwards.
---
--- A test that creates a session leaves its chat windows behind when
--- `Sessions._reset()` drops the registry (the reset does not hide the layout),
--- and in full-tab mode those windows are the tab's only ones. Collapse them
--- and replace a leftover π buffer, so the next test's new chat never wipes a
--- buffer that is still displayed in a window.
local function settle_tabs(first_tab)
    -- Flush scheduled callbacks of the session this test just created before
    -- its buffers are torn down (a pending show_loading would touch a stale
    -- buffer id in the next test).
    vim.wait(20)
    if vim.api.nvim_tabpage_is_valid(first_tab) then
        if vim.api.nvim_get_current_tabpage() ~= first_tab then
            vim.api.nvim_set_current_tabpage(first_tab)
        end
    end
    -- Hide the chats the test's sessions left open: sessions/_reset drops the
    -- registry without touching the layout, and a chat whose buffers are still
    -- displayed (or still has a scheduled show_loading) breaks the next test.
    for _, live in ipairs(Sessions.list()) do
        if live.chat then
            pcall(function()
                live.chat:hide()
            end)
        end
    end
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! only")
    local win = vim.api.nvim_get_current_win()
    if vim.startswith(vim.bo[vim.api.nvim_get_current_buf()].filetype, "pi-") then
        -- A π window pins its buffer (winfixbuf), so `:enew` would fail.
        vim.api.nvim_set_option_value("winfixbuf", false, { win = win })
        pcall(vim.api.nvim_win_set_buf, win, vim.api.nvim_create_buf(true, false))
    end
    Sessions._reset()
    require("pi.ui.workspace")._reset()
end

local function restore_stub(first_tab)
    settle_tabs(first_tab)
    Rpc.start = real_rpc.start
    Rpc.stop = real_rpc.stop
    Rpc.send = real_rpc.send
    History.list = real_history_list
    History.list_fast = real_history_list_fast
    vim.notify = real_notify
    vim.ui.select = real_select
    Worktree.detect = real_worktree.detect
    Worktree.list = real_worktree.list
    Worktree.snapshot_worktrees = real_worktree.snapshot_worktrees
    isolate_env.check(iso)
end

--- Wait until fn() is truthy; fail the spec with `what` otherwise.
local function wait_or_fail(fn, what)
    assert(vim.wait(3000, fn, 10), what)
end

--- First command of `type` sent after index `from` (0 = from start).
---@return table? cmd
---@return integer idx
local function find_after(from, type)
    for i = from + 1, #sent do
        if sent[i].type == type then
            return sent[i], i
        end
    end
    return nil, #sent
end

--- Most recent vim.ui.select call whose opts.kind matches.
---@return table?
local function last_select_call(kind)
    for i = #select_spy.calls, 1, -1 do
        if select_spy.calls[i].opts.kind == kind then
            return select_spy.calls[i]
        end
    end
    return nil
end

--- Rows the telescope finder produces for `prompt` (dynamic finder).
---@param cfg table
---@param prompt? string
---@return pi.ResumeRow[]
local function picker_rows(cfg, prompt)
    return cfg.finder.fn(prompt or "")
end

--- First session row of the picker (skipping partition titles).
---@param cfg table
---@return pi.ResumeRow?
local function first_session_row(cfg)
    for _, row in ipairs(picker_rows(cfg)) do
        if row.kind == "session" then
            return row
        end
    end
    return nil
end

--- Create the fake telescope module tree and return recording state.
local function install_fake_telescope()
    ---@class FakeTeleState
    local state = { new_cfgs = {}, maps = {}, themes = {}, entry = nil }

    package.loaded["telescope"] = {}
    package.loaded["telescope.themes"] = {
        -- Record the theme input: pickers.new(opts, defaults) gives `opts`
        -- precedence, so the titles passed here are the ones telescope uses.
        get_dropdown = function(opts)
            state.themes[#state.themes + 1] = opts
            return opts or {}
        end,
    }
    package.loaded["telescope.pickers"] = {
        new = function(_, cfg)
            state.new_cfgs[#state.new_cfgs + 1] = cfg
            return { find = function() end }
        end,
    }
    package.loaded["telescope.finders"] = {
        new_table = function(tbl)
            return tbl
        end,
        -- The resume picker uses a dynamic finder: rows are recomputed from the
        -- prompt, so specs call `cfg.finder.fn(prompt)` to see them.
        new_dynamic = function(tbl)
            return tbl
        end,
    }
    -- Mirrors the installed telescope commit: `config.values` has no
    -- `empty_sorter` (newer builds add it) and order comes from
    -- `telescope.sorters.empty()`. Modelling the real API here is what would
    -- have caught the missing `conf.empty_sorter` field.
    package.loaded["telescope.config"] = {
        values = {
            generic_sorter = function()
                return "generic_sorter"
            end,
        },
    }
    package.loaded["telescope.sorters"] = {
        empty = function()
            return {
                scoring_function = function()
                    return 1
                end,
            }
        end,
    }
    package.loaded["telescope.actions"] = {
        -- Called as a method: replace(self, replacement_fn).
        select_default = {
            replace = function(_self, fn)
                state.select_default = fn
            end,
        },
        close = function(bufnr)
            state.closed_bufnr = bufnr
        end,
    }
    package.loaded["telescope.actions.state"] = {
        get_selected_entry = function(_bufnr)
            return state.entry
        end,
        get_multi_selection = function(_bufnr)
            return state.multi or {}
        end,
        get_current_picker = function(_bufnr)
            return {
                refresh = function(_, finder)
                    state.refreshed_finder = finder
                end,
            }
        end,
    }
    return state
end

local FAKE_MODULES = {
    "telescope",
    "telescope.themes",
    "telescope.pickers",
    "telescope.finders",
    "telescope.config",
    "telescope.sorters",
    "telescope.actions",
    "telescope.actions.state",
}

local function remove_fake_telescope()
    for _, name in ipairs(FAKE_MODULES) do
        package.loaded[name] = nil
    end
end

describe("pi resume picker", function()
    local first_tab

    before_each(function()
        install_stub()
        History.list = function()
            return fake_sessions_list
                or {
                    {
                        path = T_TARGET,
                        name = nil,
                        timestamp = "2025-06-01T10:00:00.000Z",
                        first_message = "original ask",
                    },
                    {
                        path = T_OTHER,
                        name = "named session",
                        timestamp = "2025-06-02T11:00:00.000Z",
                        first_message = "",
                    },
                }
        end
        -- `collect_resume_sessions` reads through `list_fast`; mirror the
        -- per-test `History.list` stub (and restore the real one in
        -- `restore_stub`) so every resume spec keeps driving the same rows.
        History.list_fast = function(cwd)
            return History.list(cwd), {}
        end
        fake_sessions_list = nil
        first_tab = vim.api.nvim_get_current_tabpage()
    end)

    after_each(function()
        remove_fake_telescope()
        restore_stub(first_tab)
    end)

    it("falls back to vim.ui.select without telescope and carries item/file data", function()
        Sessions.resume_session()

        assert.is_not_nil(select_spy.pending)
        local call = last_select_call("pi-resume-session")
        assert.is_not_nil(call)
        assert.equals("Resume session", call.opts.prompt)
        assert.equals(2, #call.items)
        -- Single partition: flat session rows (row.item is the picker item).
        assert.equals("session", call.items[1].kind)
        assert.equals(T_TARGET, call.items[1].item.file)
        assert.equals("named session", call.items[2].item.session.name)

        -- Row rendering stays date + label.
        local label = call.opts.format_item(call.items[1])
        assert.truthy(label:find("2025%-06%-01  original ask", 1, false))
        local label2 = call.opts.format_item(call.items[2])
        assert.truthy(label2:find("2025%-06%-02  named session", 1, false))
    end)

    it("opening from the fallback picker loads the session in the current tab", function()
        local before_tabs = #vim.api.nvim_list_tabpages()

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[1])

        wait_or_fail(function()
            local switch, sidx = find_after(0, "switch_session")
            return switch ~= nil and sidx ~= nil and find_after(sidx, "get_messages") ~= nil
        end, "switch_session was not sent")

        local switch, sidx = find_after(0, "switch_session")
        assert.equals(T_TARGET, switch.sessionPath)
        assert.not_nil(find_after(sidx, "get_messages"))
        assert.equals(before_tabs, #vim.api.nvim_list_tabpages())
    end)

    it("snacks action resume_new_tab opens the picked session in a new tab", function()
        local before_tabs = #vim.api.nvim_list_tabpages()

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        assert.is_not_nil(call.opts.snacks and call.opts.snacks.actions.resume_new_tab)

        local closed = false
        call.opts.snacks.actions.resume_new_tab({
            selected = function()
                return { { item = call.items[1] } }
            end,
            close = function()
                closed = true
            end,
        })

        wait_or_fail(function()
            return #vim.api.nvim_list_tabpages() == before_tabs + 1
        end, "new tab was not opened")
        assert.is_true(closed)

        wait_or_fail(function()
            local sess = Sessions.get()
            return sess ~= nil and find_after(0, "switch_session") ~= nil
        end, "session was not loaded into the new tab")

        local switch = find_after(0, "switch_session")
        assert.equals(T_TARGET, switch.sessionPath)
        -- The live session belongs to the fresh tabpage, not the original one.
        assert.not_equals(first_tab, Sessions.get().tab)
    end)

    it("reopening a conversation that lives in another tab asks for confirmation and honours decline", function()
        -- Tab 2 hosts the very conversation being picked.
        vim.cmd("tabnew")
        local elsewhere = Sessions.get_or_create()
        assert.is_not_nil(elsewhere)
        wait_or_fail(function()
            return elsewhere.session_file == T_OTHER
        end, "live session did not capture its backend file")
        vim.cmd("tabprevious")
        assert.equals(first_tab, vim.api.nvim_get_current_tabpage())

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[2]) -- T_OTHER, live in tab 2

        wait_or_fail(function()
            return last_select_call("pi-confirm") ~= nil
        end, "confirmation dialog was not shown")

        select_spy.pending("No")
        assert.equals(nil, find_after(0, "switch_session"), "declined open must not switch sessions")
    end)

    it("confirming the duplicate-open warning switches in place", function()
        vim.cmd("tabnew")
        local elsewhere = Sessions.get_or_create()
        assert.is_not_nil(elsewhere)
        wait_or_fail(function()
            return elsewhere.session_file == T_OTHER
        end, "live session did not capture its backend file")
        vim.cmd("tabprevious")

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[2]) -- T_OTHER, live in tab 2

        wait_or_fail(function()
            return last_select_call("pi-confirm") ~= nil
        end, "confirmation dialog was not shown")
        select_spy.pending("Yes")

        wait_or_fail(function()
            return find_after(0, "switch_session") ~= nil
        end, "confirmed open must switch sessions")
        local switch = find_after(0, "switch_session")
        assert.equals(T_OTHER, switch.sessionPath)
    end)

    it("picking a session with no live copy elsewhere skips the confirmation entirely", function()
        vim.cmd("tabnew")
        local elsewhere = Sessions.get_or_create()
        assert.is_not_nil(elsewhere)
        wait_or_fail(function()
            return elsewhere.session_file == T_OTHER
        end, "live session did not capture its backend file")
        vim.cmd("tabprevious")

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[1]) -- T_TARGET: nowhere live

        wait_or_fail(function()
            return find_after(0, "switch_session") ~= nil
        end, "uncontended open must go straight through")
        assert.is_nil(last_select_call("pi-confirm"), "no confirmation expected for a non-live session")
    end)

    -- A run in flight in THIS tab is a different hazard from a copy elsewhere:
    -- the in-place resume aborts it (pi cancels the agent on switch_session), so
    -- the open asks first. `chat._streaming` is the UI flag the manager reads;
    -- `_detached_busy` is the session-level one that survives a view rebuild.
    it("a run in flight in this tab asks before replacing it and honours decline", function()
        local current = Sessions.get_or_create()
        assert.is_not_nil(current)
        current.chat._streaming = true

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[1])

        wait_or_fail(function()
            return last_select_call("pi-confirm") ~= nil
        end, "running-session confirmation was not shown")
        select_spy.pending("No")

        assert.equals(nil, find_after(0, "switch_session"), "declined open must not switch sessions")
        assert.is_true(current.chat:is_streaming(), "the running turn must keep going")
    end)

    it("confirming the running-session warning resumes the picked session in place", function()
        local current = Sessions.get_or_create()
        assert.is_not_nil(current)
        current.chat._streaming = true

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[1])

        wait_or_fail(function()
            return last_select_call("pi-confirm") ~= nil
        end, "running-session confirmation was not shown")
        select_spy.pending("Yes")

        wait_or_fail(function()
            return find_after(0, "switch_session") ~= nil
        end, "confirmed open must switch sessions")
        assert.equals(T_TARGET, find_after(0, "switch_session").sessionPath)
    end)

    it("a detached run (view-rebuild window) asks too", function()
        local current = Sessions.get_or_create()
        assert.is_not_nil(current)
        -- Chat flag already cleared, session-level run not yet settled.
        current.chat._streaming = false
        current._detached_busy = true

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[1])

        wait_or_fail(function()
            return last_select_call("pi-confirm") ~= nil
        end, "detached-run confirmation was not shown")
        select_spy.pending("No")
        assert.equals(nil, find_after(0, "switch_session"))
    end)

    it("an idle session in this tab never asks", function()
        local current = Sessions.get_or_create()
        assert.is_not_nil(current)

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.on_choice(call.items[1])

        wait_or_fail(function()
            return find_after(0, "switch_session") ~= nil
        end, "an idle tab must resume without a confirmation")
        assert.is_nil(last_select_call("pi-confirm"), "no confirmation expected for an idle session")
    end)

    it("opening in a new tab never asks about this tab's run", function()
        local current = Sessions.get_or_create()
        assert.is_not_nil(current)
        current.chat._streaming = true
        local before_tabs = #vim.api.nvim_list_tabpages()

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        call.opts.snacks.actions.resume_new_tab({
            selected = function()
                return { { item = call.items[1] } }
            end,
            close = function() end,
        })

        wait_or_fail(function()
            return #vim.api.nvim_list_tabpages() == before_tabs + 1
        end, "new tab was not opened")
        assert.is_nil(last_select_call("pi-confirm"), "a new tab must not ask about this tab's run")
    end)

    describe("with telescope installed", function()
        local tele

        --- Picker over two partitions: this checkout's session plus a managed
        --- worktree's (main newest, so its title row comes first).
        ---@return table telescope config
        local function picker_with_worktree()
            History.list = function()
                return {
                    {
                        path = T_TARGET,
                        name = "main session",
                        timestamp = "2025-06-01T10:00:00.000Z",
                        first_message = "",
                        modified = 500,
                    },
                    {
                        path = T_OTHER,
                        name = "worktree session",
                        timestamp = "2025-06-02T11:00:00.000Z",
                        first_message = "",
                        modified = 400,
                        worktree = "fix-auth",
                        worktree_info = {
                            kind = "linked",
                            name = "fix-auth",
                            path = "/tmp/pi-resume-spec/repo/.worktrees/fix-auth",
                            repo_root = "/tmp/pi-resume-spec/repo",
                        },
                    },
                }
            end
            Sessions.resume_session()
            return tele.new_cfgs[#tele.new_cfgs]
        end

        before_each(function()
            tele = install_fake_telescope()
        end)

        it("builds a dedicated picker instead of calling vim.ui.select", function()
            Sessions.resume_session()

            assert.equals(1, #tele.new_cfgs)
            assert.equals(nil, select_spy.pending, "fallback vim.ui.select must not be used")

            -- Titles live in the theme table (first pickers.new arg), which
            -- wins over get_dropdown's own results_title = false.
            local theme = tele.themes[1]
            assert.is_not_nil(theme)
            assert.equals("Resume session", theme.prompt_title)
            assert.truthy(theme.results_title:find("<CR>/o open", 1, true))
            assert.truthy(theme.results_title:find("t/<C%-t> new tab", 1, false))
            assert.truthy(theme.results_title:find("<C%-x> delete", 1, false))

            local cfg = tele.new_cfgs[1]
            assert.equals(false, theme.previewer)
            -- Rows arrive pre-filtered and pre-ordered: the picker must not
            -- re-score them, and the sorter must resolve on telescope versions
            -- that only ship `telescope.sorters.empty()`.
            local sorter = cfg.sorter
            assert.is_table(sorter)
            assert.equals("function", type(sorter.scoring_function))
            assert.equals(1, sorter.scoring_function("", ""))
            local rows = picker_rows(cfg)
            assert.equals(2, #rows)
            assert.equals("session", rows[1].kind)
            assert.equals(T_TARGET, rows[1].item.file)
        end)

        it("resolves the order-preserving sorter across telescope versions", function()
            -- Installed builds: only `telescope.sorters.empty()` exists.
            local sorter = Sessions._resume_sorter()
            assert.is_table(sorter)
            assert.equals("function", type(sorter.scoring_function))
            assert.equals(1, sorter.scoring_function("pi", "pi"))

            -- Newer builds: `config.values.empty_sorter()` wins.
            local values = require("telescope.config").values
            values.empty_sorter = function()
                return {
                    scoring_function = function()
                        return 1
                    end,
                    origin = "config",
                }
            end
            assert.equals("config", Sessions._resume_sorter().origin)
            values.empty_sorter = nil

            -- Neither API: degrade to the generic sorter instead of crashing.
            local sorters = require("telescope.sorters")
            local real_empty = sorters.empty
            sorters.empty = nil
            assert.equals("generic_sorter", Sessions._resume_sorter())
            sorters.empty = real_empty
        end)

        it("maps o/t/<C-t> and opens rows via select_default and <C-t>", function()
            local before_tabs = #vim.api.nvim_list_tabpages()

            Sessions.resume_session()
            local cfg = tele.new_cfgs[1]
            cfg.attach_mappings(7, function(_modes, lhs, fn)
                tele.maps[lhs] = fn
            end)

            -- select_default -> current tab.
            tele.entry = { value = first_session_row(cfg) }
            tele.select_default()
            wait_or_fail(function()
                local switch, sidx = find_after(0, "switch_session")
                return switch ~= nil and sidx ~= nil and find_after(sidx, "get_messages") ~= nil
            end, "select_default did not open in place")
            local switch = find_after(0, "switch_session")
            assert.equals(T_TARGET, switch.sessionPath)
            assert.equals(before_tabs, #vim.api.nvim_list_tabpages())
            assert.equals(7, tele.closed_bufnr)

            -- normal-mode o -> current tab too.
            install_stub()
            local base_o = #sent
            Sessions.resume_session()
            cfg = tele.new_cfgs[2]
            cfg.attach_mappings(8, function(_modes, lhs, fn)
                tele.maps[lhs] = fn
            end)
            tele.entry = { value = first_session_row(cfg) }
            local o_target_path = tele.entry.value.item.file
            assert.equals(T_TARGET, o_target_path)
            tele.maps["o"]()
            wait_or_fail(function()
                return find_after(base_o, "switch_session") ~= nil
            end, "o did not open in place")

            -- normal-mode t -> new tab.
            local tabs_before_t = #vim.api.nvim_list_tabpages()
            install_stub()
            local base_t = #sent
            Sessions.resume_session()
            cfg = tele.new_cfgs[3]
            cfg.attach_mappings(9, function(_modes, lhs, fn)
                tele.maps[lhs] = fn
            end)
            tele.entry = { value = first_session_row(cfg) }
            tele.maps["t"]()

            wait_or_fail(function()
                return #vim.api.nvim_list_tabpages() == tabs_before_t + 1
                    and find_after(base_t, "switch_session") ~= nil
            end, "t did not open a new tab")

            -- <C-t> (bound in insert mode, n mode is the same opener) -> new tab.
            local tabs_before_ct = #vim.api.nvim_list_tabpages()
            install_stub()
            local base_ct = #sent
            Sessions.resume_session()
            cfg = tele.new_cfgs[4]
            cfg.attach_mappings(10, function(_modes, lhs, fn)
                tele.maps[lhs] = fn
            end)
            tele.entry = { value = first_session_row(cfg) }
            tele.maps["<C-t>"]()
            wait_or_fail(function()
                return #vim.api.nvim_list_tabpages() == tabs_before_ct + 1
                    and find_after(base_ct, "switch_session") ~= nil
            end, "<C-t> did not open a new tab")
        end)

        it("groups rows by checkout and steps over a group row when opening", function()
            local cfg = picker_with_worktree()
            cfg.attach_mappings(11, function(_modes, lhs, fn)
                tele.maps[lhs] = fn
            end)

            local rows = picker_rows(cfg)
            assert.are.same(
                { "group", "session", "group", "session" },
                vim.tbl_map(function(row)
                    return row.kind
                end, rows)
            )
            -- Main checkout: project name, no worktree glyph.
            assert.is_false(rows[1].worktree)
            -- Linked worktree: the glyph names the checkout.
            assert.is_true(rows[3].worktree)
            assert.truthy(rows[3].text:find("󰙅 fix-auth", 1, true))

            -- A title row is not resumable: select_default opens the session below it.
            tele.entry = { value = rows[1], index = 1 }
            tele.select_default()
            wait_or_fail(function()
                local switch, sidx = find_after(0, "switch_session")
                return switch ~= nil and sidx ~= nil and find_after(sidx, "get_messages") ~= nil
            end, "select_default on a group row did not open the next session")
            assert.equals(T_TARGET, find_after(0, "switch_session").sessionPath)
        end)

        it("puts the checkout the tab's session runs in first, ahead of recency", function()
            -- The tab runs in a linked checkout: a worktree session keeps its
            -- own cwd while Neovim's cwd stays wherever it was started, so the
            -- anchor must come from the session, not from `getcwd()`.
            local AUTH = "/tmp/pi-resume-spec/repo/.worktrees/fix-auth"
            local REPO = "/tmp/pi-resume-spec/repo"
            Worktree.detect = function(dir)
                if dir == AUTH then
                    return { kind = "linked", name = "fix-auth", path = AUTH, repo_root = REPO }
                end
                return { kind = "main", name = vim.fs.basename(dir), path = dir, repo_root = dir }
            end

            local sess = Sessions.get_or_create()
            assert.is_not_nil(sess)
            sess.cwd = AUTH

            History.list = function()
                return {
                    {
                        path = T_TARGET,
                        name = "main session",
                        timestamp = "2025-06-01T10:00:00.000Z",
                        first_message = "",
                        modified = 900,
                    },
                    {
                        path = T_OTHER,
                        name = "worktree session",
                        timestamp = "2025-06-02T11:00:00.000Z",
                        first_message = "",
                        modified = 100,
                        worktree = "fix-auth",
                        worktree_info = { kind = "linked", name = "fix-auth", path = AUTH, repo_root = REPO },
                    },
                }
            end

            Sessions.resume_session()
            local rows = picker_rows(tele.new_cfgs[#tele.new_cfgs])

            -- The main checkout's session is far newer, yet the session's own
            -- checkout leads and the rest follows recency.
            assert.are.same(
                { "group", "session", "group", "session" },
                vim.tbl_map(function(row)
                    return row.kind
                end, rows)
            )
            assert.equals(AUTH, rows[1].partition)
            assert.is_true(rows[1].worktree)
            assert.equals("main", rows[3].partition)
            assert.equals(T_OTHER, rows[2].item.file)
        end)

        it("re-filters per prompt, keeping a matched session under its title", function()
            local cfg = picker_with_worktree()

            -- "worktree session" matches only the worktree row's text, not the
            -- main checkout's; the fix-auth group must survive because its
            -- session does, even though the title itself does not match.
            local rows = cfg.finder.fn("worktree session")
            assert.are.same(
                { "group", "session" },
                vim.tbl_map(function(row)
                    return row.kind
                end, rows)
            )
            assert.equals(T_OTHER, rows[2].item.file)
            -- R3: a session row never repeats its checkout context.
            assert.is_nil(rows[2].text:find("fix-auth", 1, true))
            assert.is_nil(rows[2].text:find("󰙅", 1, true))

            -- A query with no match yields no rows (and therefore no titles).
            assert.equals(0, #cfg.finder.fn("zzz-no-match"))

            -- The empty prompt restores both partitions, main first (its
            -- session is newer).
            assert.are.same(
                { "group", "session", "group", "session" },
                vim.tbl_map(function(row)
                    return row.kind
                end, cfg.finder.fn(""))
            )
        end)

        it("re-runs the ranking per prompt and keeps telescope's sorter order-preserving", function()
            History.list = function()
                return {
                    {
                        path = T_TARGET,
                        name = "main session",
                        timestamp = "2025-06-03T10:00:00.000Z",
                        first_message = "",
                        modified = 500,
                    },
                    {
                        path = T_OTHER,
                        name = "auth review",
                        timestamp = "2025-06-02T11:00:00.000Z",
                        first_message = "",
                        modified = 200,
                        worktree = "polish",
                        worktree_info = {
                            kind = "linked",
                            name = "polish",
                            path = "/tmp/pi-resume-spec/repo/.worktrees/polish",
                            repo_root = "/tmp/pi-resume-spec/repo",
                        },
                    },
                    {
                        path = "/tmp/pi-resume-spec/repo/.worktrees/fix-auth.jsonl",
                        name = "deploy notes",
                        timestamp = "2025-06-01T10:00:00.000Z",
                        first_message = "",
                        modified = 100,
                        worktree = "fix-auth",
                        worktree_info = {
                            kind = "linked",
                            name = "fix-auth",
                            path = "/tmp/pi-resume-spec/repo/.worktrees/fix-auth",
                            repo_root = "/tmp/pi-resume-spec/repo",
                        },
                    },
                }
            end
            Sessions.resume_session()
            local cfg = tele.new_cfgs[#tele.new_cfgs]
            assert.is_table(cfg.sorter)
            assert.equals(1, cfg.sorter.scoring_function("fix-auth", "2025-06-01  deploy notes"))

            local function texts(prompt)
                local out = {}
                for _, row in ipairs(cfg.finder.fn(prompt)) do
                    out[#out + 1] = row.kind == "group" and ("group:" .. row.text) or row.text
                end
                return out
            end

            local main_title = vim.fs.basename(vim.fn.getcwd())
            assert.are.same({
                "group:" .. main_title,
                "2025-06-03  main session",
                "group:󰙅 polish",
                "2025-06-02  auth review",
                "group:󰙅 fix-auth",
                "2025-06-01  deploy notes",
            }, texts(""))

            -- "auth": fix-auth's partition-name match (class 0) outranks
            -- polish's session-label-only match (class 1) even though polish's
            -- session is newer. The finder recomputes on every prompt.
            local rows = cfg.finder.fn("auth")
            assert.are.same(
                { "group", "session", "group", "session" },
                vim.tbl_map(function(row)
                    return row.kind
                end, rows)
            )
            assert.equals("fix-auth", rows[1].text:gsub("^󰙅 ", ""))
            assert.equals("deploy notes", rows[2].item.session.name)
            assert.equals("polish", rows[3].text:gsub("^󰙅 ", ""))
            assert.equals("auth review", rows[4].item.session.name)

            -- "deploy": only fix-auth's matching session survives.
            assert.are.same({
                "group:󰙅 fix-auth",
                "2025-06-01  deploy notes",
            }, texts("deploy"))

            -- Empty prompt again: ranking recomputes back to recency order.
            assert.are.same({
                "group:" .. main_title,
                "2025-06-03  main session",
                "group:󰙅 polish",
                "2025-06-02  auth review",
                "group:󰙅 fix-auth",
                "2025-06-01  deploy notes",
            }, texts(""))
        end)

        it("deletes only session rows when a title row is multi-selected", function()
            local cfg = picker_with_worktree()
            cfg.attach_mappings(13, function(_modes, lhs, fn)
                tele.maps[lhs] = fn
            end)
            local rows = picker_rows(cfg)
            tele.multi = { { value = rows[1] }, { value = rows[2] } }

            local removed = {}
            local real_remove = os.remove
            os.remove = function(path)
                removed[#removed + 1] = path
                return true
            end
            local orig_confirm = vim.fn.confirm
            vim.fn.confirm = function()
                return 1 -- Yes
            end
            tele.maps["<C-x>"]()
            vim.fn.confirm = orig_confirm
            os.remove = real_remove

            assert.are.same({ T_TARGET }, removed, "the title row is not a deletion target")
        end)

        it("keeps group rows out of the <C-x> selection", function()
            local cfg = picker_with_worktree()
            cfg.attach_mappings(12, function(_modes, lhs, fn)
                tele.maps[lhs] = fn
            end)
            local rows = picker_rows(cfg)
            tele.multi = { { value = rows[1] }, { value = rows[2] } }

            local confirmed = nil
            local orig_confirm = vim.fn.confirm
            vim.fn.confirm = function(msg)
                confirmed = msg
                return 2 -- No: this spec only checks which rows count as targets.
            end
            tele.maps["<C-x>"]()
            vim.fn.confirm = orig_confirm

            assert.equals("Delete session?", confirmed, "a group row must not count as a deletion target")
        end)
    end)

    it("excludes sub-sessions registered in the manifest", function()
        local Manifest = require("pi.subsessions.manifest")
        local orig_load = Manifest.load
        Manifest.load = function()
            return { ["child-session-id"] = { parent_id = "parent-session-id" } }
        end

        History.list = function()
            return {
                {
                    path = T_TARGET,
                    id = "parent-session-id",
                    name = "parent",
                    timestamp = "2025-06-01T10:00:00.000Z",
                    first_message = "parent ask",
                },
                {
                    path = T_OTHER,
                    id = "child-session-id",
                    name = "child worker",
                    timestamp = "2025-06-02T11:00:00.000Z",
                    first_message = "child task",
                },
            }
        end

        Sessions.resume_session()
        local call = last_select_call("pi-resume-session")
        Manifest.load = orig_load

        assert.equals(1, #call.items)
        assert.equals("parent-session-id", call.items[1].item.session.id)
    end)

    it("resolves a real telescope Sorter when telescope is installed", function()
        local root = vim.fn.expand("~/.local/share/nvim/lazy/telescope.nvim")
        if vim.fn.isdirectory(root) == 0 then
            return -- telescope not installed (CI): nothing to resolve for real
        end

        -- Load the actual plugin, the way the user's editor does. The stubs
        -- above mirror the installed commit, but only the real modules can
        -- prove that the API symbol exists (a stub once hid a missing one).
        vim.opt.runtimepath:prepend(root)
        local sorters = require("telescope.sorters")
        local real_empty = sorters.empty
        local used_empty = false
        sorters.empty = function()
            used_empty = true
            return real_empty()
        end
        local sorter = Sessions._resume_sorter()
        sorters.empty = real_empty

        assert.is_true(used_empty, "without config.values.empty_sorter the picker must use telescope.sorters.empty")
        assert.is_table(sorter)
        assert.equals("function", type(sorter.scoring_function))
        assert.equals(1, sorter.scoring_function("pi", "pi", {}))
        assert.equals("function", type(require("telescope.finders").new_dynamic))

        -- Partition titles rely on `display` returning (text, hl_group).
        local entry_display = require("telescope.pickers.entry_display")
        local entry = {
            value = { text = "󰙅 fix-auth" },
            display = function(e)
                return e.value.text, "PiSessionsListWorktree"
            end,
        }
        local text, hl = entry_display.resolve({ _increment = function() end }, entry)
        assert.equals("󰙅 fix-auth", text)
        assert.equals("PiSessionsListWorktree", hl)
    end)
end)

-- Cross-checkout collection (`resume_session` → `collect_resume_sessions`).
--
-- Which checkouts the picker enumerates is a collection question, so these
-- specs assert the rows the collection produces (through the `vim.ui.select`
-- fallback, which receives the final row list) rather than the layout rules —
-- those live in `tests/resume_layout_spec.lua`.
describe("pi resume picker cross-checkout collection", function()
    local Manifest = require("pi.subsessions.manifest")
    local real_load = Manifest.load
    local real_path = Manifest.path

    local dir
    local ext
    local calls
    local first_tab
    local tele

    --- A row as `History.list` returns it.
    ---@param path string
    ---@param id string
    ---@param modified integer
    ---@param name string
    ---@return pi.SessionInfo
    local function session(path, id, modified, name)
        return {
            path = path,
            id = id,
            name = name,
            timestamp = "2025-06-01T10:00:00.000Z",
            first_message = "",
            modified = modified,
        }
    end

    --- A checkout `snapshot_worktrees` reports: gone from disk, patch on hand.
    ---@param path string
    ---@param name string
    ---@return table
    local function recovered(path, name)
        return {
            kind = "linked",
            name = name,
            path = path,
            repo_root = dir,
            git_dir = dir .. "/.git/worktrees/" .. name,
            common_dir = dir .. "/.git",
            missing = true,
            prunable = true,
        }
    end

    --- Group titles / session texts of the final rows, in display order.
    ---
    --- Rows come from the telescope picker's dynamic finder (the fake
    --- telescope module records it), so a real telescope left on the
    --- runtimepath by another spec cannot change the path under test.
    ---@return string[] titles
    ---@return string[] sessions
    local function collect_rows()
        local cfg = tele.new_cfgs[#tele.new_cfgs]
        local rows = cfg.finder.fn("")
        local titles, sessions = {}, {}
        for _, row in ipairs(rows) do
            if row.kind == "group" then
                if row.worktree then
                    titles[#titles + 1] = row.text
                end
            else
                sessions[#sessions + 1] = row.text
            end
        end
        return titles, sessions
    end

    before_each(function()
        install_stub()
        tele = install_fake_telescope()
        first_tab = vim.api.nvim_get_current_tabpage()
        calls = { list = 0, snapshot = 0 }
        -- A repository whose only trace of other checkouts is git's own
        -- registry: no `<repo>/.worktrees`, no snapshot store.
        dir = vim.fn.tempname()
        vim.fn.mkdir(dir .. "/.git/worktrees", "p")
        ext = dir .. "/external"
        vim.fn.mkdir(ext, "p")
        Worktree.detect = function()
            return { kind = "main", path = dir, repo_root = dir, common_dir = dir .. "/.git" }
        end
        Worktree.list = function(_, cb)
            calls.list = calls.list + 1
            cb({
                {
                    kind = "linked",
                    name = "external",
                    path = ext,
                    repo_root = dir,
                    git_dir = dir .. "/.git/worktrees/external",
                    common_dir = dir .. "/.git",
                    head = "",
                    detached = true,
                },
            }, nil)
        end
        Worktree.snapshot_worktrees = function()
            calls.snapshot = calls.snapshot + 1
            return {}
        end
        History.list = function()
            return { session(dir .. "/main.jsonl", "main", 100, "main work") }
        end
        History.list_fast = function(cwd)
            return History.list(cwd), {}
        end
    end)

    after_each(function()
        Manifest.load = real_load
        Manifest.path = real_path
        pcall(vim.fn.delete, dir, "rf")
        remove_fake_telescope()
        restore_stub(first_tab)
    end)

    it("enumerates a linked worktree created outside pi", function()
        History.list = function(cwd)
            if cwd == ext then
                return { session(ext .. "/top.jsonl", "top", 200, "external work") }
            end
            return { session(dir .. "/main.jsonl", "main", 100, "main work") }
        end

        Sessions.resume_session()

        assert.equals(1, calls.list, "git enumeration must not be limited to pi-managed checkouts")
        local titles, sessions = collect_rows()
        assert.same({ "󰙅 external" }, titles)
        assert.same({ "2025-06-01  external work", "2025-06-01  main work" }, sessions)
    end)

    it("drops sub-session transcripts from a per-checkout listing", function()
        History.list = function(cwd)
            if cwd == ext then
                return {
                    session(ext .. "/top.jsonl", "top", 200, "external work"),
                    session(ext .. "/kid.jsonl", "kid", 300, "subagent run"),
                }
            end
            return { session(dir .. "/main.jsonl", "main", 100, "main work") }
        end
        Manifest.load = function(cwd)
            if cwd == ext then
                return { kid = { parent_id = "parent" } }
            end
            return {}
        end

        Sessions.resume_session()

        local titles, sessions = collect_rows()
        assert.same({ "󰙅 external" }, titles)
        assert.same({ "2025-06-01  external work", "2025-06-01  main work" }, sessions)
        for _, text in ipairs(sessions) do
            assert.is_nil(text:find("subagent run", 1, true), "a child transcript must not be a resumable row")
        end
    end)

    it("keeps a snapshot-recoverable checkout only while it holds a top-level session", function()
        local recovered_top = dir .. "/.worktrees/recovered"
        local recovered_child = dir .. "/.worktrees/dead-kid"
        Worktree.list = function(_, cb)
            calls.list = calls.list + 1
            cb({}, nil)
        end
        Worktree.snapshot_worktrees = function()
            calls.snapshot = calls.snapshot + 1
            return { recovered(recovered_top, "recovered"), recovered(recovered_child, "dead-kid") }
        end
        History.list = function(cwd)
            if cwd == recovered_top then
                return { session(recovered_top .. "/t.jsonl", "t", 200, "recovered work") }
            end
            if cwd == recovered_child then
                return { session(recovered_child .. "/k.jsonl", "k", 400, "subagent run") }
            end
            return { session(dir .. "/main.jsonl", "main", 100, "main work") }
        end
        Manifest.load = function(cwd)
            if cwd == recovered_child then
                return { k = { parent_id = "parent" } }
            end
            return {}
        end

        Sessions.resume_session()

        local titles, sessions = collect_rows()
        -- The dead `sub-*` checkout holds only a child transcript, so it
        -- contributes neither a title nor a row: no ghost partition.
        assert.same({ "󰙅 recovered" }, titles)
        assert.same({ "2025-06-01  recovered work", "2025-06-01  main work" }, sessions)
    end)

    it("finds a child recorded only in the main checkout's manifest", function()
        -- Neovim runs somewhere other than the main checkout (`dir`), so the
        -- only evidence that this row is a sub-session is the main checkout's
        -- manifest — not Neovim's cwd, not the dead checkout's own.
        local dead = dir .. "/.worktrees/sub-dead"
        Worktree.list = function(_, cb)
            calls.list = calls.list + 1
            cb({}, nil)
        end
        Worktree.snapshot_worktrees = function()
            calls.snapshot = calls.snapshot + 1
            return { recovered(dead, "sub-dead") }
        end
        History.list = function(cwd)
            if cwd == dead then
                return { session(dead .. "/k.jsonl", "kid", 200, "subagent run") }
            end
            return { session(dir .. "/main.jsonl", "main", 100, "main work") }
        end
        Manifest.load = function(cwd)
            if cwd == dir then
                return { kid = { parent_id = "parent" } }
            end
            return {}
        end

        Sessions.resume_session()

        -- One surviving partition: a flat list, and no `󰙅 sub-dead` title.
        local titles, sessions = collect_rows()
        assert.same({}, titles)
        assert.same({ "2025-06-01  main work" }, sessions)
    end)

    it("never spawns git when the repository has no other checkout", function()
        pcall(vim.fn.delete, dir .. "/.git", "rf")

        Sessions.resume_session()

        assert.equals(0, calls.list, "a single-checkout repository keeps the historical flat list")
        assert.equals(0, calls.snapshot)
        local titles, sessions = collect_rows()
        assert.same({}, titles)
        assert.same({ "2025-06-01  main work" }, sessions)
    end)

    it("caches the manifest child set and re-reads only when the manifest changes", function()
        local manifest_file = vim.fn.tempname() .. "-manifest.json"
        local function write_manifest(entries)
            local file = assert(io.open(manifest_file, "w"))
            file:write(vim.json.encode(entries))
            file:close()
        end
        write_manifest({ ["child-1"] = { parent_id = "parent-1" } })
        HistoryCache._reset()

        -- One workspace's manifest scope: no extra checkouts to query.
        Worktree.detect = function()
            return { kind = "main", path = dir, repo_root = dir, common_dir = dir .. "/.git" }
        end
        Worktree.list = function(_, cb)
            cb({}, nil)
        end
        Worktree.snapshot_worktrees = function()
            return {}
        end
        History.list = function()
            return {
                session(dir .. "/main.jsonl", "main", 100, "main work"),
                session(dir .. "/child-1.jsonl", "child-1", 200, "child one"),
                session(dir .. "/child-2.jsonl", "child-2", 300, "child two"),
            }
        end
        Manifest.path = function()
            return manifest_file
        end
        local load_calls = 0
        Manifest.load = function(cwd)
            load_calls = load_calls + 1
            return real_load(cwd)
        end

        Sessions.resume_session()
        assert.equals(1, load_calls)
        local _, first = collect_rows()
        assert.same({ "2025-06-01  main work", "2025-06-01  child two" }, first)

        -- Unchanged manifest: the validated child set serves the picker from cache.
        Sessions.resume_session()
        assert.equals(1, load_calls)
        local _, second = collect_rows()
        assert.same({ "2025-06-01  main work", "2025-06-01  child two" }, second)

        -- Rewriting changes the stat fingerprint; the cache misses, invalidates
        -- the in-memory manifest and reads the new child row.
        write_manifest({
            ["child-1"] = { parent_id = "parent-1" },
            ["child-2"] = { parent_id = "parent-1" },
        })
        Sessions.resume_session()
        assert.equals(2, load_calls)
        local _, third = collect_rows()
        assert.same({ "2025-06-01  main work" }, third)

        pcall(vim.fn.delete, manifest_file)
    end)
end)
