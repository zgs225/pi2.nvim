-- Startup budget (`AGENTS.md` § *Startup cost is a hard budget*): `pi.setup()`
-- runs inside the first `<leader>ap`, so it must not walk the disk backstop —
-- one manifest per workspace ever used, thousands of them on a long-lived
-- machine. `rebuild_statuses()` used to open and decode all of them
-- synchronously (~590–870 ms measured); the setup path now rebuilds only the
-- scopes a tab can show (`rebuild_visible_statuses`) and reconciles the rest on
-- a chunked timer (`schedule_background_rebuild`).
--
-- The sweep itself must stay inside a frame budget too: a single `vim.fn.glob`
-- over the store measured 128–987 ms in one chunk, so the disk enumeration is
-- incremental (`Manifest.open_disk_scope_cursor`) and every chunk does a bounded
-- amount of work while the user is already typing.
--
-- These specs pin that contract:
--   - the visible rebuild asks `Manifest.scopes` for `disk = false` and reads
--     nothing outside the cwd / live-session scopes,
--   - the deferred sweep still covers every remaining disk scope, over several
--     bounded chunks (never the whole store in one),
--   - `pi.setup()` never calls `Manifest.scopes({ disk = true })` synchronously,
--   - scheduling is idempotent and `_reset_background_rebuild()` stops it.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")
local Sessions = require("pi.sessions.manager")
local Subsessions = require("pi.subsessions")

Config.setup({})

--- Mirror of the private encode_cwd() so the spec can lay out a sessions dir.
---@param cwd string
---@return string
local function encode_cwd(cwd)
    local encoded = cwd:gsub("^[\\/]", ""):gsub("[\\/:]", "-")
    return "--" .. encoded .. "--"
end

describe("startup sub-session budget", function()
    local agent_dir
    local cwd
    local other_cwd
    local saved_agent_dir
    local saved_env
    local saved_cwd
    local saved_list_all
    local saved_get_by_id

    ---@param ws string
    ---@return string
    local function sessions_dir(ws)
        return agent_dir .. "/sessions/" .. encode_cwd(ws)
    end

    ---@param ws string
    ---@return string
    local function manifest_path(ws)
        return sessions_dir(ws) .. "/.pi2-subsessions.json"
    end

    --- Seed one `active` child row with no transcript on disk, so a rebuild can
    --- only turn it `dormant` — the visible proof that the scope was processed.
    ---@param path string manifest path
    ---@param id string
    local function seed_child_at(path, id)
        local manifest = Manifest.load_at(path)
        manifest[id] = {
            _id = id,
            parent_id = "parent-1",
            name = "child " .. id,
            task_prompt = "task",
            config = {},
            status = "active",
            reported = false,
            created_at = "2026-09-01T00:00:00Z",
            last_active_at = "2026-09-01T00:00:00Z",
        }
        assert(Manifest.save_at(manifest, path))
    end

    ---@param ws string
    ---@param id string
    local function seed_child(ws, id)
        seed_child_at(manifest_path(ws), id)
    end

    ---@param ws string
    ---@param id string
    ---@return string?
    local function status_of(ws, id)
        local entry = Manifest.load_at(manifest_path(ws))[id]
        return type(entry) == "table" and entry.status or nil
    end

    --- Seed `n` `active` rows whose transcript exists and is newer than
    --- `last_active_at`, so every row costs a real inference (stat + header read
    --- + tail read) — the shape of the oversized manifests that used to consume a
    --- whole chunk budget.
    ---@param ws string
    ---@param n integer
    local function seed_rows(ws, n)
        local manifest = Manifest.load_at(manifest_path(ws))
        for i = 1, n do
            local id = "row-" .. i
            local transcript = sessions_dir(ws) .. "/2026-09-01T00-00-00-000Z_" .. id .. ".jsonl"
            local f = assert(io.open(transcript, "w"))
            f:write(
                vim.json.encode({ type = "session", version = 3, id = id, timestamp = "2026-09-01T00:00:00Z" }) .. "\n"
            )
            f:write(vim.json.encode({ type = "message", message = { role = "assistant", content = "done" } }) .. "\n")
            f:close()
            manifest[id] = {
                _id = id,
                parent_id = "parent-1",
                name = "row " .. i,
                task_prompt = "task",
                config = {},
                status = "active",
                reported = false,
                created_at = "2026-09-01T00:00:00Z",
                last_active_at = "2026-09-01T00:00:00Z",
            }
        end
        assert(Manifest.save_at(manifest, manifest_path(ws)))
    end

    before_each(function()
        agent_dir = vim.fn.tempname()
        cwd = vim.fn.tempname()
        other_cwd = vim.fn.tempname()
        vim.fn.mkdir(cwd, "p")
        vim.fn.mkdir(other_cwd, "p")
        cwd = assert(vim.uv.fs_realpath(cwd))
        other_cwd = assert(vim.uv.fs_realpath(other_cwd))
        vim.fn.mkdir(sessions_dir(cwd), "p")
        vim.fn.mkdir(sessions_dir(other_cwd), "p")

        saved_agent_dir = Config.options.agent_dir
        saved_env = vim.env.PI_CODING_AGENT_DIR
        saved_cwd = vim.fn.getcwd()
        saved_list_all = Sessions.list_all
        saved_get_by_id = Sessions.get_by_id

        Config.options.agent_dir = agent_dir
        -- `pi.setup()` re-derives `agent_dir` from the environment, so the env
        -- var has to point at the temp store too (G17 isolation).
        vim.env.PI_CODING_AGENT_DIR = agent_dir
        vim.cmd("cd " .. vim.fn.fnameescape(cwd))
        -- No live sessions: the visible scopes are exactly the cwd.
        Sessions.list_all = function()
            return {}
        end
        Sessions.get_by_id = function()
            return nil
        end
        Manifest._reset()
        Subsessions._reset_background_rebuild()
    end)

    after_each(function()
        Subsessions._reset_background_rebuild()
        Sessions.list_all = saved_list_all
        Sessions.get_by_id = saved_get_by_id
        Config.options.agent_dir = saved_agent_dir
        vim.env.PI_CODING_AGENT_DIR = saved_env
        vim.cmd("cd " .. vim.fn.fnameescape(saved_cwd))
        vim.fn.delete(agent_dir, "rf")
        vim.fn.delete(cwd, "rf")
        vim.fn.delete(other_cwd, "rf")
        Manifest._reset()
    end)

    it("rebuild_visible_statuses rebuilds the cwd scope only", function()
        seed_child(cwd, "child-cwd")
        seed_child(other_cwd, "child-other")

        local scopes_opts = {}
        local loaded = {}
        local real_scopes = Manifest.scopes
        local real_load_at = Manifest.load_at
        Manifest.scopes = function(opts)
            scopes_opts[#scopes_opts + 1] = opts or {}
            return real_scopes(opts)
        end
        Manifest.load_at = function(path)
            loaded[#loaded + 1] = path
            return real_load_at(path)
        end
        local ok, err = pcall(Subsessions.rebuild_visible_statuses)
        Manifest.scopes = real_scopes
        Manifest.load_at = real_load_at
        assert(ok, err)

        assert.equals(1, #scopes_opts, "the visible rebuild asks for scopes exactly once")
        assert.is_false(scopes_opts[1].disk, "the visible rebuild must not request the disk backstop")
        assert.is_true(#loaded >= 1, "the cwd manifest must actually be rebuilt")
        for _, path in ipairs(loaded) do
            assert.equals(
                manifest_path(cwd),
                path,
                "no manifest outside the cwd / live-session scopes may be read on the startup path"
            )
        end
        assert.equals("dormant", status_of(cwd, "child-cwd"))
        assert.equals("active", status_of(other_cwd, "child-other"), "the disk backstop belongs to the deferred sweep")
    end)

    it("the deferred sweep covers the remaining disk scopes", function()
        seed_child(cwd, "child-cwd")
        seed_child(other_cwd, "child-other")

        Subsessions.rebuild_visible_statuses()
        assert.equals("active", status_of(other_cwd, "child-other"))

        Subsessions.schedule_background_rebuild()
        assert.is_true(Subsessions._background_rebuild_running())
        assert.is_true(
            vim.wait(5000, function()
                return status_of(other_cwd, "child-other") == "dormant"
            end, 10),
            "the sweep must reconcile a workspace no live session reports"
        )
        assert.is_false(Subsessions._background_rebuild_running(), "the timer stops once the enumeration is exhausted")
    end)

    it("pi.setup never scans the disk backstop synchronously", function()
        seed_child(cwd, "child-cwd")
        seed_child(other_cwd, "child-other")

        local scopes_calls = {}
        local real_scopes = Manifest.scopes
        Manifest.scopes = function(opts)
            scopes_calls[#scopes_calls + 1] = opts or {}
            return real_scopes(opts)
        end

        -- A project loop prompt exists on disk: setup must not require the
        -- resolver or stat/read loop.md (resolution is per loop start/round).
        vim.fn.mkdir(cwd .. "/.pi", "p")
        local loop_md = cwd .. "/.pi/loop.md"
        local loop_md_file = assert(io.open(loop_md, "w"))
        loop_md_file:write("prompt from disk")
        loop_md_file:close()
        local saved_loop_prompt = package.loaded["pi.loop_prompt"]
        local saved_loop_module = package.loaded["pi.loop"]
        local saved_loop_store_module = package.loaded["pi.loop_store"]
        local saved_loop_marker_module = package.loaded["pi.loop_marker"]
        local saved_cron_module = package.loaded["pi.cron"]
        local saved_tz_module = package.loaded["pi.tz"]
        local saved_loop_cfg = vim.deepcopy(Config.options.loop)
        local saved_xdg = vim.env.XDG_DATA_HOME
        local saved_tzdir = vim.env.TZDIR
        package.loaded["pi.loop_prompt"] = nil
        package.loaded["pi.loop"] = nil
        package.loaded["pi.loop_store"] = nil
        package.loaded["pi.loop_marker"] = nil
        package.loaded["pi.cron"] = nil
        package.loaded["pi.tz"] = nil
        -- Point both configured and default loop persistence dirs inside the
        -- temp agent dir, with a seeded record present: setup must touch none.
        local loop_persist_dir = agent_dir .. "/loops"
        vim.fn.mkdir(loop_persist_dir, "p")
        local seeded_loop = assert(io.open(loop_persist_dir .. "/deadbeef.json", "w"))
        seeded_loop:write('{"version":1,"loops":{}}')
        seeded_loop:close()
        -- Seed a temp zoneinfo root: setup must never read timezone files.
        local zoneinfo_dir = agent_dir .. "/zoneinfo"
        vim.fn.mkdir(zoneinfo_dir, "p")
        local seeded_zone = assert(io.open(zoneinfo_dir .. "/UTC", "w"))
        seeded_zone:write("TZif fixture sentinel")
        seeded_zone:close()
        vim.env.TZDIR = zoneinfo_dir
        local xdg_root = agent_dir .. "/xdg"
        vim.env.XDG_DATA_HOME = xdg_root
        Config.options.loop = vim.tbl_deep_extend("force", Config.options.loop or {}, {
            persist = true,
            persist_dir = loop_persist_dir,
        })
        local loop_prompt_io = 0
        local loop_store_io = 0
        local zoneinfo_io = 0
        local loop_default_dir = xdg_root .. "/pi/loops"
        local function count_loop_path(path)
            if type(path) ~= "string" then
                return
            end
            if path:match("loop%.md$") then
                loop_prompt_io = loop_prompt_io + 1
            end
            if path:sub(1, #loop_persist_dir) == loop_persist_dir then
                loop_store_io = loop_store_io + 1
            elseif path:sub(1, #loop_default_dir) == loop_default_dir then
                loop_store_io = loop_store_io + 1
            end
            if path:find("zoneinfo", 1, true) then
                zoneinfo_io = zoneinfo_io + 1
            end
        end
        local real_fs_stat = vim.uv.fs_stat
        local real_fs_lstat = vim.uv.fs_lstat
        local real_fs_open = vim.uv.fs_open
        local real_fs_opendir = vim.uv.fs_opendir
        local real_fs_mkdir = vim.uv.fs_mkdir
        local real_fs_scandir = vim.uv.fs_scandir
        vim.uv.fs_stat = function(path, ...)
            count_loop_path(path)
            return real_fs_stat(path, ...)
        end
        vim.uv.fs_lstat = function(path, ...)
            count_loop_path(path)
            return real_fs_lstat(path, ...)
        end
        vim.uv.fs_open = function(path, ...)
            count_loop_path(path)
            return real_fs_open(path, ...)
        end
        if type(real_fs_opendir) == "function" then
            vim.uv.fs_opendir = function(path, ...)
                count_loop_path(path)
                return real_fs_opendir(path, ...)
            end
        end
        if type(real_fs_mkdir) == "function" then
            vim.uv.fs_mkdir = function(path, ...)
                count_loop_path(path)
                return real_fs_mkdir(path, ...)
            end
        end
        if type(real_fs_scandir) == "function" then
            vim.uv.fs_scandir = function(path, ...)
                count_loop_path(path)
                return real_fs_scandir(path, ...)
            end
        end
        local ok, err = pcall(function()
            require("pi").setup({})
        end)
        local loop_prompt_loaded = package.loaded["pi.loop_prompt"]
        local loop_module_loaded = package.loaded["pi.loop"]
        local loop_store_loaded = package.loaded["pi.loop_store"]
        local loop_marker_loaded = package.loaded["pi.loop_marker"]
        local cron_module_loaded = package.loaded["pi.cron"]
        local tz_module_loaded = package.loaded["pi.tz"]
        Manifest.scopes = real_scopes
        vim.uv.fs_stat = real_fs_stat
        vim.uv.fs_lstat = real_fs_lstat
        vim.uv.fs_open = real_fs_open
        if type(real_fs_opendir) == "function" then
            vim.uv.fs_opendir = real_fs_opendir
        end
        if type(real_fs_mkdir) == "function" then
            vim.uv.fs_mkdir = real_fs_mkdir
        end
        if type(real_fs_scandir) == "function" then
            vim.uv.fs_scandir = real_fs_scandir
        end
        package.loaded["pi.loop_prompt"] = saved_loop_prompt
        package.loaded["pi.loop"] = saved_loop_module
        package.loaded["pi.loop_store"] = saved_loop_store_module
        package.loaded["pi.loop_marker"] = saved_loop_marker_module
        package.loaded["pi.cron"] = saved_cron_module
        package.loaded["pi.tz"] = saved_tz_module
        Config.options.loop = saved_loop_cfg
        vim.env.XDG_DATA_HOME = saved_xdg
        vim.env.TZDIR = saved_tzdir
        assert(ok, err)

        assert.is_true(#scopes_calls >= 1, "setup must still rebuild the visible scopes")
        for i, opts in ipairs(scopes_calls) do
            assert.is_false(
                opts.disk == true,
                ("setup called Manifest.scopes({ disk = true }) synchronously (call %d)"):format(i)
            )
        end
        assert.equals("dormant", status_of(cwd, "child-cwd"))
        assert.equals("active", status_of(other_cwd, "child-other"), "setup must leave the disk backstop to the sweep")
        assert.is_nil(loop_prompt_loaded, "setup must not require pi.loop_prompt")
        assert.equals(0, loop_prompt_io, "setup must not stat/open loop.md files")
        assert.is_nil(loop_module_loaded, "setup must not require pi.loop")
        assert.is_nil(loop_store_loaded, "setup must not require pi.loop_store")
        assert.is_nil(loop_marker_loaded, "setup must not require pi.loop_marker")
        assert.is_nil(cron_module_loaded, "setup must not require pi.cron")
        assert.is_nil(tz_module_loaded, "setup must not require pi.tz")
        assert.equals(0, loop_store_io, "setup must perform zero I/O in the loop persist dir")
        assert.equals(0, zoneinfo_io, "setup must perform zero timezone/zoneinfo I/O")
    end)

    it("sweeps a large store in bounded chunks", function()
        -- 450 workspaces: more than two chunks even at the per-chunk cap, so the
        -- sweep cannot have enumerated or rebuilt the store in one go.
        local total = 450
        local fake_dirs = {}
        for i = 1, total do
            local dir = agent_dir .. "/sessions/--fake-" .. i .. "--"
            vim.fn.mkdir(dir, "p")
            seed_child_at(dir .. "/.pi2-subsessions.json", "child-" .. i)
            fake_dirs[i] = dir
        end

        local readdir_calls, max_batch = 0, 0
        local real_readdir = vim.uv.fs_readdir
        vim.uv.fs_readdir = function(dir, cb)
            local entries = real_readdir(dir, cb)
            readdir_calls = readdir_calls + 1
            if type(entries) == "table" and #entries > max_batch then
                max_batch = #entries
            end
            return entries
        end
        Subsessions.schedule_background_rebuild()
        local finished = vim.wait(30000, function()
            return not Subsessions._background_rebuild_running()
        end, 10)
        vim.uv.fs_readdir = real_readdir

        assert.is_true(finished, "the sweep must finish")
        local stats = Subsessions._sweep_stats()
        assert.is_true(stats.chunks > 1, "the store must be swept over several chunks, not one")
        assert.is_true(
            stats.max_chunk_units <= 200,
            ("one chunk examined %d workspaces — it must stay bounded"):format(stats.max_chunk_units)
        )
        -- Wall clock is only a coarse guard here — under the suite's parallel
        -- load a chunk legitimately takes longer. The structural bounds (units
        -- per chunk, readdir batch size below) are what pin the incremental
        -- enumeration; this one catches a regression to a single blocking scan
        -- of the whole tree (128–987 ms on the author's store).
        assert.is_true(
            stats.max_chunk_ms < 250,
            ("the slowest chunk blocked the loop for %.1f ms"):format(stats.max_chunk_ms)
        )
        -- The directory scan is incremental too: no single `fs_readdir` may hand
        -- back the whole directory (the fallback scandir path has no batches).
        if type(vim.uv.fs_opendir) == "function" then
            assert.is_true(readdir_calls >= 2, "a 450-directory store must take several readdir batches")
            assert.is_true(max_batch <= 128, ("one fs_readdir returned %d entries"):format(max_batch))
        end
        for i = 1, total do
            local entry = Manifest.load_at(fake_dirs[i] .. "/.pi2-subsessions.json")["child-" .. i]
            assert.equals("dormant", entry.status, ("workspace %d was never swept"):format(i))
        end
    end)

    it("splits one oversized manifest's rows across chunks", function()
        -- One workspace whose manifest holds thousands of rows that each need a
        -- real transcript inference: a single chunk would spend far more than the
        -- budget on this manifest alone (the author's tree has an 8.6 MB manifest
        -- with 909 such rows, worth 40–60 ms).
        local total = 2000
        seed_rows(cwd, total)

        Subsessions.schedule_background_rebuild()
        local finished = vim.wait(60000, function()
            return not Subsessions._background_rebuild_running()
        end, 10)
        assert.is_true(finished, "the sweep must finish")

        local stats = Subsessions._sweep_stats()
        -- Structural proof, independent of machine speed: no single chunk may
        -- walk every row of the manifest, and no row may be skipped.
        assert.is_true(stats.rows >= total, ("only %d of %d rows were visited"):format(stats.rows, total))
        assert.is_true(
            stats.max_chunk_rows < total,
            ("one chunk visited %d of %d rows — rows must be chunked"):format(stats.max_chunk_rows, total)
        )
        assert.is_true(stats.chunks >= 2, "the manifest's rows must be visited over several chunks")
        -- Fully rebuilt AND written back: reloading from disk must show the
        -- inferred statuses, so the deferred save happened after the last row.
        Manifest._reset()
        local manifest = Manifest.load_at(manifest_path(cwd))
        for i = 1, total do
            local entry = manifest["row-" .. i]
            assert.is_table(entry, ("row %d vanished"):format(i))
            assert.equals("completed", entry.status, ("row %d was never rebuilt"):format(i))
        end
    end)

    it("scheduling twice starts one sweep", function()
        seed_child(other_cwd, "child-other")

        local opens = 0
        local real_open = Manifest.open_disk_scope_cursor
        Manifest.open_disk_scope_cursor = function(...)
            opens = opens + 1
            return real_open(...)
        end
        Subsessions.schedule_background_rebuild()
        Subsessions.schedule_background_rebuild()
        local finished = vim.wait(5000, function()
            return not Subsessions._background_rebuild_running()
        end, 10)
        Manifest.open_disk_scope_cursor = real_open

        assert.is_true(finished, "the sweep must finish")
        assert.equals(1, opens, "a second schedule must not start a second sweep")
        assert.equals("dormant", status_of(other_cwd, "child-other"))
    end)

    it("_reset_background_rebuild stops a pending sweep", function()
        seed_child(other_cwd, "child-other")

        local opens, pulls = 0, 0
        local real_open = Manifest.open_disk_scope_cursor
        local real_next = Manifest.next_disk_scope_name
        Manifest.open_disk_scope_cursor = function(...)
            opens = opens + 1
            return real_open(...)
        end
        Manifest.next_disk_scope_name = function(cursor)
            pulls = pulls + 1
            return real_next(cursor)
        end
        Subsessions.schedule_background_rebuild()
        Subsessions._reset_background_rebuild()
        -- Give the already-scheduled chunk callback a chance to run: it must
        -- find the sweep stopped and do nothing.
        vim.wait(150, function()
            return false
        end, 10)
        Manifest.open_disk_scope_cursor = real_open
        Manifest.next_disk_scope_name = real_next

        assert.equals(0, opens, "a stopped sweep must not open the enumeration")
        assert.equals(0, pulls, "a stopped sweep must not pull a single name")
        assert.equals(0, Subsessions._sweep_stats().chunks)
        assert.is_false(Subsessions._background_rebuild_running())
        assert.equals("active", status_of(other_cwd, "child-other"))
    end)
end)
