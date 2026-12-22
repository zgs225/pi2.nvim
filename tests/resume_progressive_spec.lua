-- :PiResume progressive picker: header-only rows open immediately with the `…`
-- placeholder, then `pi.sessions.history_fill` resolves the full metadata in
-- the background and refreshes the open telescope picker.
--
-- Drives the real manager + real History.parse/HistoryCache against temp
-- session files, with the telescope module tree faked (as in
-- resume_picker_spec.lua) so `picker:refresh()` can be observed.

-- Hermetic agent dir (G17), before any pi module require.
local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local Sessions = require("pi.sessions.manager")
local History = require("pi.sessions.history")
local HistoryCache = require("pi.sessions.history_cache")
local HistoryFill = require("pi.sessions.history_fill")
local Worktree = require("pi.worktree")
local Pi = require("pi")

Config.setup({})
Pi.setup({})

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

--- Install a minimal fake telescope tree. `pickers.new(...)` returns a picker
--- with a `refresh()` spy; `find()` returns nil (like the real Picker:find()),
--- so the manager must keep the picker object it created.
---@return { new_cfgs: table[], refreshes: integer, last_cfg: table? }
local function install_fake_telescope()
    local state = { new_cfgs = {}, refreshes = 0, last_cfg = nil }
    package.loaded["telescope"] = {}
    package.loaded["telescope.themes"] = {
        get_dropdown = function(opts)
            return opts or {}
        end,
    }
    package.loaded["telescope.pickers"] = {
        new = function(_, cfg)
            state.last_cfg = cfg
            state.new_cfgs[#state.new_cfgs + 1] = cfg
            local picker = {
                prompt_bufnr = nil, -- fake picker: no real prompt buffer
                find = function()
                    -- Real telescope's Picker:find() returns nothing.
                end,
                refresh = function()
                    state.refreshes = state.refreshes + 1
                end,
            }
            return picker
        end,
    }
    package.loaded["telescope.finders"] = {
        new_dynamic = function(tbl)
            return tbl
        end,
    }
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
        select_default = {
            replace = function() end,
        },
        close = function() end,
    }
    package.loaded["telescope.actions.state"] = {
        get_selected_entry = function()
            return nil
        end,
        get_multi_selection = function()
            return {}
        end,
        get_current_picker = function()
            return nil
        end,
    }
    return state
end

local function remove_fake_telescope()
    for _, name in ipairs(FAKE_MODULES) do
        package.loaded[name] = nil
    end
end

--- Write a minimal pi session JSONL file.
---@param path string
---@param opts { id: string, timestamp: string, cwd: string, first_message: string, name?: string }
local function write_session(path, opts)
    local lines = {
        vim.json.encode({ type = "session", version = 3, id = opts.id, timestamp = opts.timestamp, cwd = opts.cwd }),
        vim.json.encode({
            type = "message",
            id = "u1",
            parentId = vim.NIL,
            timestamp = opts.timestamp,
            message = {
                role = "user",
                content = { { type = "text", text = opts.first_message } },
            },
        }),
    }
    if opts.name then
        lines[#lines + 1] = vim.json.encode({
            type = "session_info",
            timestamp = opts.timestamp,
            name = opts.name,
        })
    end
    local file = assert(io.open(path, "w"))
    file:write(table.concat(lines, "\n") .. "\n")
    file:close()
end

describe("pi resume progressive metadata fill", function()
    local real = {
        parse = History.parse,
        read_header = History.read_header,
        list_fast = History.list_fast,
        detect = Worktree.detect,
        list = Worktree.list,
        snapshot_worktrees = Worktree.snapshot_worktrees,
        notify = vim.notify,
        select = vim.ui.select,
    }
    local saved_cache_base
    local cache_base
    local tmp
    local select_called

    before_each(function()
        HistoryFill._reset()
        cache_base = vim.fn.tempname() .. "-cache"
        saved_cache_base = HistoryCache._set_base_dir(cache_base)
        HistoryCache._reset()
        tmp = vim.fn.tempname()
        vim.fn.mkdir(tmp, "p")
        select_called = false
        vim.ui.select = function()
            select_called = true
        end
        vim.notify = function() end
        Worktree.detect = function()
            return nil
        end
        Worktree.list = function(_, callback)
            callback(nil, nil)
        end
        Worktree.snapshot_worktrees = function()
            return {}
        end
        History.list_fast = function()
            return {}, {}
        end
    end)

    after_each(function()
        HistoryFill._reset()
        HistoryCache._set_base_dir(saved_cache_base)
        HistoryCache._reset()
        remove_fake_telescope()
        History.parse = real.parse
        History.read_header = real.read_header
        History.list_fast = real.list_fast
        Worktree.detect = real.detect
        Worktree.list = real.list
        Worktree.snapshot_worktrees = real.snapshot_worktrees
        vim.notify = real.notify
        vim.ui.select = real.select
        Sessions._reset()
        pcall(vim.fn.delete, tmp, "rf")
        pcall(vim.fn.delete, cache_base, "rf")
        isolate_env.check(iso)
    end)

    it("opens with … rows, then refreshes with parsed first_message and name", function()
        local file_named = tmp .. "/2025-06-01T10-00-00-000Z_sess-named.jsonl"
        local file_first = tmp .. "/2025-06-02T10-00-00-000Z_sess-first.jsonl"
        write_session(file_named, {
            id = "sess-named",
            timestamp = "2025-06-01T10:00:00.000Z",
            cwd = tmp,
            first_message = "named ask",
            name = "named session",
        })
        write_session(file_first, {
            id = "sess-first",
            timestamp = "2025-06-02T10:00:00.000Z",
            cwd = tmp,
            first_message = "first user message",
        })

        local header_named = History.read_header(file_named)
        local header_first = History.read_header(file_first)
        assert.is_not_nil(header_named)
        assert.is_not_nil(header_first)
        assert.is_true(header_named._pending)
        assert.is_true(header_first._pending)

        History.list_fast = function(cwd)
            if cwd == nil then
                return { header_named, header_first }, { file_named, file_first }
            end
            return {}, {}
        end

        local tele = install_fake_telescope()
        Sessions.resume_session()

        assert.is_false(select_called, "telescope picker must be used")
        assert.equals(1, #tele.new_cfgs)
        local cfg = tele.new_cfgs[1]
        local rows = cfg.finder.fn("")

        -- The picker is open immediately, before any transcript is parsed.
        assert.equals(2, #rows)
        assert.equals("2025-06-01  …", rows[1].text)
        assert.equals("2025-06-02  …", rows[2].text)
        assert.is_true(rows[1].item.session._pending)
        assert.is_true(rows[2].item.session._pending)
        assert.equals("", rows[1].item.session.first_message)
        assert.is_nil(rows[1].item.session.name)
        assert.equals(0, tele.refreshes)

        assert.is_true(
            vim.wait(3000, function()
                return tele.refreshes > 0
                    and rows[1].item.session._pending == nil
                    and rows[2].item.session._pending == nil
            end, 10),
            "background fill did not complete and refresh the picker"
        )

        local updated = cfg.finder.fn("")
        assert.equals("2025-06-01  named session", updated[1].text)
        assert.equals("2025-06-02  first user message", updated[2].text)
        assert.equals("named ask", updated[1].item.session.first_message)
        assert.equals("named session", updated[1].item.session.name)
        assert.equals("first user message", updated[2].item.session.first_message)
        assert.is_nil(updated[2].item.session.name)
        assert.is_nil(updated[1].item.session._pending)

        local stats = HistoryFill._stats()
        assert.equals(1, stats.jobs)
        assert.equals(2, stats.parsed)
        assert.equals(0, stats.cache_hits)
        assert.is_true(stats.steps >= 1)
        assert.is_true(stats.max_step_ms >= 0)
    end)

    it("dedupes a shared path, applies to every session, and hits the warm cache next", function()
        local file = tmp .. "/2025-06-03T10-00-00-000Z_sess-shared.jsonl"
        write_session(file, {
            id = "sess-shared",
            timestamp = "2025-06-03T10:00:00.000Z",
            cwd = tmp,
            first_message = "shared ask",
            name = "shared session",
        })
        local dir = History.get_sessions_dir(nil)

        ---@param path string
        ---@return table
        local function pending(path)
            return {
                path = path,
                timestamp = "2025-06-03T10:00:00.000Z",
                modified = 0,
                first_message = "",
                _pending = true,
            }
        end

        local a, b = pending(file), pending(file)
        local updates = {}
        local job = HistoryFill.start({
            { path = file, session = a, dir = dir },
            { path = file, session = b, dir = dir },
        }, function(changed)
            updates[#updates + 1] = changed
        end)
        assert.is_false(job.done())
        assert.is_true(vim.wait(3000, function()
            return job.done()
        end, 10))

        assert.equals("shared ask", a.first_message)
        assert.equals("shared session", a.name)
        assert.is_nil(a._pending)
        assert.equals("shared ask", b.first_message)
        assert.is_nil(b._pending)
        assert.equals(1, HistoryFill._stats().parsed)
        assert.is_true(#updates >= 1)
        assert.equals(2, updates[#updates], "the final completion callback sees both entries")

        -- The completed job saved the cache; a fresh cache load serves the
        -- next job without reparsing the transcript.
        HistoryFill._reset()
        HistoryCache._reset()
        local c = pending(file)
        local job2 = HistoryFill.start({ { path = file, session = c, dir = dir } }, function() end)
        assert.is_true(vim.wait(3000, function()
            return job2.done()
        end, 10))
        assert.equals("shared ask", c.first_message)
        assert.equals("shared session", c.name)
        assert.equals(0, HistoryFill._stats().parsed)
        assert.equals(1, HistoryFill._stats().cache_hits)
    end)

    it("stop() mid-job skips applied entries and keeps a concurrent job's accounting intact", function()
        local files = {}
        for i = 1, 4 do
            local file = ("%s/2025-06-0%dT10-00-00-000Z_sess-%d.jsonl"):format(tmp, i, i)
            write_session(file, {
                id = "sess-" .. i,
                timestamp = ("2025-06-0%dT10:00:00.000Z"):format(i),
                cwd = tmp,
                first_message = "ask " .. i,
                name = ("session %d"):format(i),
            })
            files[i] = file
        end
        local dir = History.get_sessions_dir(nil)

        ---@param path string
        ---@return table
        local function pending(path)
            return {
                path = path,
                timestamp = "2025-06-01T10:00:00.000Z",
                modified = 0,
                first_message = "",
                _pending = true,
            }
        end

        -- Slow the first path past the 100 ms update throttle so job A's
        -- on_update fires after only that path is applied; the callback stops
        -- job A while its second path is still waiting and job B has two
        -- queued paths. Before the fix, stop() also decremented for the
        -- already-applied entry and stranded job B's last path.
        History.parse = function(path)
            if path == files[1] then
                local deadline = vim.uv.hrtime() + 110 * 1e6
                while vim.uv.hrtime() < deadline do
                end
            end
            return real.parse(path)
        end

        local a1, a2 = pending(files[1]), pending(files[2])
        local b1, b2 = pending(files[3]), pending(files[4])
        local stopped = false
        local updates_a, updates_b = {}, {}
        local job_a
        job_a = HistoryFill.start({
            { path = files[1], session = a1, dir = dir },
            { path = files[2], session = a2, dir = dir },
        }, function(changed)
            updates_a[#updates_a + 1] = changed
            if not stopped then
                stopped = true
                job_a.stop()
            end
        end)
        local job_b = HistoryFill.start({
            { path = files[3], session = b1, dir = dir },
            { path = files[4], session = b2, dir = dir },
        }, function(changed)
            updates_b[#updates_b + 1] = changed
        end)

        assert.is_true(
            vim.wait(3000, function()
                return job_a.done() and job_b.done()
            end, 10),
            "job B must complete after job A stops mid-drain"
        )
        assert.is_true(stopped)
        assert.equals("ask 1", a1.first_message)
        assert.is_nil(a1._pending)
        -- Job A's second path was cancelled before it was applied.
        assert.is_true(a2._pending)
        assert.equals("", a2.first_message)
        assert.equals("ask 3", b1.first_message)
        assert.is_nil(b1._pending)
        assert.equals("ask 4", b2.first_message)
        assert.is_nil(b2._pending)
        assert.equals(1, updates_a[1])
        local total_b = 0
        for _, changed in ipairs(updates_b) do
            total_b = total_b + changed
        end
        assert.equals(2, total_b, "job B's entries are all reported exactly once")
        local stats = HistoryFill._stats()
        assert.equals(2, stats.jobs)
        assert.equals(3, stats.parsed)
    end)

    it("stop() before any tick cancels the job cleanly and closes the timer", function()
        local file = tmp .. "/2025-06-05T10-00-00-000Z_sess-stop.jsonl"
        write_session(file, {
            id = "sess-stop",
            timestamp = "2025-06-05T10:00:00.000Z",
            cwd = tmp,
            first_message = "never parsed",
        })
        local dir = History.get_sessions_dir(nil)
        local s = {
            path = file,
            timestamp = "2025-06-05T10:00:00.000Z",
            modified = 0,
            first_message = "",
            _pending = true,
        }
        local updates = {}
        local job = HistoryFill.start({ { path = file, session = s, dir = dir } }, function(changed)
            updates[#updates + 1] = changed
        end)
        assert.is_false(job.done())
        job.stop()
        assert.is_true(job.done())
        assert.is_true(s._pending)
        assert.equals("", s.first_message)
        assert.equals(0, #updates)

        -- A leaked timer would tick during this wait; with the timer closed
        -- nothing runs and the stats stay empty.
        assert.is_false(vim.wait(80, function()
            return HistoryFill._stats().steps > 0 or s._pending == nil
        end, 10))
        assert.equals(0, HistoryFill._stats().steps)
        assert.equals(0, HistoryFill._stats().parsed)

        -- A fresh job recreates the timer and completes normally.
        local s2 = {
            path = file,
            timestamp = "2025-06-05T10:00:00.000Z",
            modified = 0,
            first_message = "",
            _pending = true,
        }
        local job2 = HistoryFill.start({ { path = file, session = s2, dir = dir } }, function() end)
        assert.is_true(vim.wait(3000, function()
            return job2.done()
        end, 10))
        assert.equals("never parsed", s2.first_message)
        assert.is_nil(s2._pending)
        assert.equals(2, HistoryFill._stats().jobs)
    end)
end)
