-- Regression: :PiResume must not re-parse every transcript on every call.
--
-- `History.list` runs `History.parse` over every `.jsonl` in a workspace's
-- sessions directory, and `parse` reads a transcript end to end (header, first
-- user message, latest `session_info` name). On a long-lived machine that is
-- ~1.4 k files / ~930 MB and 1.6-2 s per resume, all of it re-derived from files
-- that did not change since the previous listing.
--
-- `pi.sessions.history_cache` keeps that metadata per sessions directory,
-- validated by a stat fingerprint (`mtime.sec/nsec`, `size`, `ctime.sec/nsec`),
-- and `History.list_fast` lists from cached rows + headers only. These specs pin
-- the contract the resume path depends on: what is cached, what invalidates it,
-- that a warm listing opens no transcript at all, and that a header-only listing
-- never pretends to have read a message.

-- Hermetic agent dir (G17) and hermetic cache base: the cache default lives in
-- `stdpath("cache")/pi/session-history`, which a spec must never write into.
-- Both must be redirected BEFORE any `require("pi…")`.
local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local History = require("pi.sessions.history")
local HistoryCache = require("pi.sessions.history_cache")

Config.setup({})

local real_parse = History.parse

--- Original `vim.fn.getftime`, kept so a spec that forbids it always restores the
--- real one (a throwing stub must never leak into the next test).
local real_getftime = vim.fn.getftime

--- Paths `History.parse` was called with since the last reset (the spy below is
--- transparent, so every test can assert on cache behaviour without changing it).
---@type string[]
local parsed = {}

---@return string resolved temp dir
local function make_dir()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    return assert(vim.uv.fs_realpath(dir))
end

--- Mirror of the module's private path encoding (the directory name pi uses).
---@param cwd string
---@return string
local function encode_cwd(cwd)
    local encoded = cwd:gsub("^[\\/]", ""):gsub("[\\/:]", "-")
    return "--" .. encoded .. "--"
end

--- Write a session file at `<dir>/2024-01-01T00-00-00_<id>.jsonl`.
---@param dir string sessions dir of one workspace
---@param id string
---@param opts? { cwd?: string, message?: string, name?: string }
---@return string path
local function write_session(dir, id, opts)
    opts = opts or {}
    local path = ("%s/2024-01-01T00-00-00_%s.jsonl"):format(dir, id)
    local entries = {
        { type = "session", version = 3, id = id, timestamp = "2024-01-01T00:00:00.000Z", cwd = opts.cwd },
        { type = "message", message = { role = "user", content = opts.message or ("hello " .. id) } },
        { type = "session_info", name = opts.name or ("name " .. id) },
    }
    local f = assert(io.open(path, "w"))
    for _, entry in ipairs(entries) do
        f:write(vim.json.encode(entry) .. "\n")
    end
    f:close()
    return path
end

--- Append a `session_info` rename: the latest name wins, so this is a real edit
--- that changes the file's size and mtime without changing its header.
---@param path string
---@param name string
local function append_name(path, name)
    local f = assert(io.open(path, "a"))
    f:write(vim.json.encode({ type = "session_info", name = name }) .. "\n")
    f:close()
end

describe("session metadata cache", function()
    local agent_dir ---@type string
    local cwd ---@type string
    local sessions_dir ---@type string
    local cache_base ---@type string
    local saved_agent_dir ---@type string?
    local saved_cwd ---@type string
    local saved_cache_base ---@type string?

    --- Decoded cache payload of the current sessions dir (fails the spec, never
    --- the listing, when the file is unreadable).
    ---@return table
    local function read_cache()
        local f = assert(io.open(HistoryCache.cache_path(sessions_dir), "r"))
        local content = f:read("*a")
        f:close()
        return vim.json.decode(content)
    end

    --- Rewrite the cache file with `mutate(payload)` applied, then drop the
    --- in-memory handle so the next listing re-reads the file.
    ---@param mutate fun(payload: table)
    local function rewrite_cache(mutate)
        local payload = read_cache()
        mutate(payload)
        local f = assert(io.open(HistoryCache.cache_path(sessions_dir), "w"))
        f:write(vim.json.encode(payload))
        f:close()
        HistoryCache._reset()
        parsed = {}
    end

    --- Write a manifest-shaped file (the cache never decodes it, it only
    --- fingerprints it) and return its path plus the stat a caller would pass.
    ---@param name string file name inside the sessions dir
    ---@return string path, pi.StatResult stat
    local function write_manifest(name)
        local path = sessions_dir .. "/" .. name
        local f = assert(io.open(path, "w"))
        f:write(vim.json.encode({ ["child-1"] = { parent_id = "p" } }) .. "\n")
        f:close()
        return path, assert(HistoryCache.stat(path))
    end

    before_each(function()
        agent_dir = make_dir()
        cwd = make_dir()
        cache_base = make_dir() .. "/cache"
        saved_agent_dir = Config.options.agent_dir
        saved_cwd = vim.fn.getcwd()
        Config.options.agent_dir = agent_dir
        vim.cmd("cd " .. vim.fn.fnameescape(cwd))
        sessions_dir = agent_dir .. "/sessions/" .. encode_cwd(cwd)
        vim.fn.mkdir(sessions_dir, "p")

        saved_cache_base = HistoryCache._set_base_dir(cache_base)
        HistoryCache._reset()
        parsed = {}

        -- Transparent spy: records the call and delegates to the real parser.
        History.parse = function(path)
            parsed[#parsed + 1] = path
            return real_parse(path)
        end
    end)

    after_each(function()
        History.parse = real_parse
        vim.fn.getftime = real_getftime
        HistoryCache._set_base_dir(saved_cache_base)
        HistoryCache._reset()
        Config.options.agent_dir = saved_agent_dir
        vim.cmd("cd " .. vim.fn.fnameescape(saved_cwd))
        vim.fn.delete(agent_dir, "rf")
        vim.fn.delete(cwd, "rf")
        vim.fn.delete(vim.fn.fnamemodify(cache_base, ":h"), "rf")
        isolate_env.check(iso)
    end)

    it("puts the cache under the plugin cache dir by default", function()
        local previous = HistoryCache._set_base_dir(nil)
        assert.are.equal(cache_base, previous)
        assert.are.equal(vim.fn.stdpath("cache") .. "/pi/session-history", HistoryCache.base_dir())

        HistoryCache._set_base_dir(cache_base)
        assert.are.equal(cache_base, HistoryCache.base_dir())
        -- one file per sessions directory, derived from its path
        local path = HistoryCache.cache_path(sessions_dir)
        assert.are.equal(cache_base, vim.fn.fnamemodify(path, ":h"))
        assert.is_truthy(path:match("%.json$"))
    end)

    it("caches a cold listing so a warm one parses nothing", function()
        write_session(sessions_dir, "a", { message = "first prompt" })
        write_session(sessions_dir, "b")

        local cold = History.list()
        assert.are.equal(2, #cold)
        assert.are.equal(2, #parsed)
        local cached = 0
        for _ in pairs(read_cache().entries or {}) do
            cached = cached + 1
        end
        assert.are.equal(2, cached)

        parsed = {}
        -- The warm path must not even ask for the mtime: `modified` comes from the
        -- stored entry, not from `getftime` (one syscall per file adds up).
        vim.fn.getftime = function()
            error("getftime must not run on the warm listing path")
        end
        local ok_warm, warm = pcall(History.list)
        vim.fn.getftime = real_getftime
        assert.is_true(ok_warm, tostring(warm))
        assert.are.equal(0, #parsed)
        -- Same data, fresh tables that carry the path and never the pending flag.
        assert.are.same(cold, warm)
        for i, info in ipairs(warm) do
            assert.are.equal(cold[i].path, info.path)
            assert.is_nil(info._pending)
        end
    end)

    it("reparses only the file that changed", function()
        write_session(sessions_dir, "a")
        local changed = write_session(sessions_dir, "b", { name = "b before" })
        History.list()
        assert.are.equal(2, #parsed)

        parsed = {}
        append_name(changed, "b after")

        local list = History.list()
        assert.are.equal(1, #parsed)
        assert.are.equal(changed, parsed[1])
        local names = {}
        for _, info in ipairs(list) do
            names[info.id] = info.name
        end
        assert.are.equal("b after", names.b)
        assert.are.equal("name a", names.a)
    end)

    it("rebuilds a corrupt cache file", function()
        write_session(sessions_dir, "c1")
        History.list()

        local f = assert(io.open(HistoryCache.cache_path(sessions_dir), "w"))
        f:write("{ this is not json")
        f:close()
        HistoryCache._reset()
        parsed = {}

        assert.are.equal(1, #History.list())
        assert.are.equal(1, #parsed)
        assert.are.equal(1, read_cache().version)
    end)

    it("ignores a cache file it cannot trust", function()
        write_session(sessions_dir, "t1")
        History.list()

        local mutations = {
            function(payload)
                payload.version = 99
            end,
            function(payload)
                payload.dir = payload.dir .. "-elsewhere"
            end,
            function(payload)
                -- a row whose fingerprint cannot be compared is skipped, not trusted
                payload.entries = { ["/nonsense.jsonl"] = { fp = { 1 }, info = { id = "x" } } }
            end,
        }
        for _, mutate in ipairs(mutations) do
            rewrite_cache(mutate)
            assert.are.equal(1, #History.list())
            assert.are.equal(1, #parsed)
        end
    end)

    it("prunes entries for files that were deleted", function()
        local keep = write_session(sessions_dir, "keep")
        local gone = write_session(sessions_dir, "gone")
        History.list()
        assert.is_not_nil(read_cache().entries[gone])

        os.remove(gone)
        HistoryCache._reset()

        local list = History.list()
        assert.are.equal(1, #list)
        assert.are.equal(keep, list[1].path)
        assert.is_nil(read_cache().entries[gone])
        assert.is_not_nil(read_cache().entries[keep])
    end)

    it("writes the cache atomically and leaves no temp file behind", function()
        local path = write_session(sessions_dir, "s1")
        History.list()

        local dir = vim.fn.fnamemodify(HistoryCache.cache_path(sessions_dir), ":h")
        assert.are.equal(0, #vim.fn.glob(dir .. "/*.tmp.*", false, true))

        local payload = read_cache()
        assert.are.equal(1, payload.version)
        assert.are.equal(sessions_dir, payload.dir)
        local entry = payload.entries[path]
        assert.is_not_nil(entry)
        assert.are.equal(5, #entry.fp) -- mtime.sec, mtime.nsec, size, ctime.sec, ctime.nsec
        assert.are.equal("s1", entry.info.id)
        assert.is_nil(entry.info.path) -- the path is the key, not a field
        assert.is_nil(entry.info._pending) -- a cached row is a complete one
    end)

    it("degrades to the cold path when the cache cannot be written", function()
        write_session(sessions_dir, "w1")
        -- A regular file where the cache directory belongs: mkdir -p must fail.
        local blocker = cwd .. "/blocked"
        local f = assert(io.open(blocker, "w"))
        f:write("not a directory\n")
        f:close()
        HistoryCache._set_base_dir(blocker .. "/cache")
        HistoryCache._reset()

        local list = History.list()
        assert.are.equal(1, #list)
        assert.are.equal("w1", list[1].id)
        -- Rebuilt in memory rather than fatal: the listing stays usable.
        assert.are.equal(1, #History.list())
    end)

    it("lists a cold directory from headers only", function()
        local first = write_session(sessions_dir, "f1", { cwd = cwd, message = "first prompt" })
        write_session(sessions_dir, "f2")

        local sessions, pending = History.list_fast()
        assert.are.equal(2, #sessions)
        assert.are.equal(2, #pending)
        assert.are.equal(0, #parsed) -- no transcript was parsed
        -- Header-only rows are not cached: the next full listing must still parse.
        assert.is_nil(vim.uv.fs_stat(HistoryCache.cache_path(sessions_dir)))

        local by_id = {}
        for _, info in ipairs(sessions) do
            by_id[info.id] = info
        end
        local head = by_id.f1
        assert.is_not_nil(head)
        -- Known from the header alone.
        assert.are.equal(first, head.path)
        assert.are.equal("2024-01-01T00:00:00.000Z", head.timestamp)
        assert.are.equal(cwd, head.cwd)
        assert.is_true(head.modified > 0)
        assert.is_true(head._pending)
        -- Deliberately not read yet.
        assert.are.equal("", head.first_message)
        assert.is_nil(head.name)
    end)

    it("serves list_fast from the cache once it is warm", function()
        write_session(sessions_dir, "g1", { message = "first prompt" })
        write_session(sessions_dir, "g2")

        History.list()
        assert.are.equal(2, #parsed)

        local sessions, pending = History.list_fast()
        assert.are.equal(0, #pending)
        assert.are.equal(2, #parsed) -- unchanged: no parse on the cache-hit path
        assert.are.equal(2, #sessions)
        local by_id = {}
        for _, info in ipairs(sessions) do
            assert.is_nil(info._pending)
            by_id[info.id] = info
        end
        assert.are.equal("first prompt", by_id.g1.first_message)
        assert.are.equal("name g1", by_id.g1.name)
        assert.are.equal("name g2", by_id.g2.name)
    end)

    it("reads a header without touching the transcript", function()
        local path = write_session(sessions_dir, "r1", { cwd = cwd, message = "not read yet", name = "n" })

        local info = History.read_header(path)
        assert.is_not_nil(info)
        assert.are.equal(path, info.path)
        assert.are.equal("r1", info.id)
        assert.are.equal("2024-01-01T00:00:00.000Z", info.timestamp)
        assert.are.equal(cwd, info.cwd)
        assert.are.equal("", info.first_message)
        assert.is_nil(info.name)
        assert.is_true(info._pending)
        -- modified comes from the stat handed in, not from reading the file
        local stat = HistoryCache.stat(path)
        assert.are.equal(stat.mtime.sec, info.modified)
        assert.are.equal(stat.mtime.sec, History.read_header(path, stat).modified)
    end)

    it("rejects a missing or invalid header", function()
        local broken = sessions_dir .. "/broken.jsonl"
        local f = assert(io.open(broken, "w"))
        f:write("not a session header\n")
        f:close()
        assert.is_nil(History.read_header(broken))

        local other = sessions_dir .. "/other.jsonl"
        local g = assert(io.open(other, "w"))
        g:write(vim.json.encode({ type = "message" }) .. "\n")
        g:close()
        assert.is_nil(History.read_header(other))

        assert.is_nil(History.read_header(sessions_dir .. "/absent.jsonl"))
    end)

    -- `:PiResume` hides sub-session transcripts from the picker, and deriving
    -- "which ids are children" means decoding the workspace's whole manifest.
    -- The derived set is a function of that file, so it rides the same cache.
    it("caches a manifest's child session ids", function()
        local manifest, stat = write_manifest("subsessions.json")
        local cache = HistoryCache.load(sessions_dir)
        assert.is_nil(cache:get_children(manifest, stat))

        -- set form, with junk that must never become an id
        cache:put_children(manifest, stat, { a = true, b = true, [""] = true, [3] = false })
        local ids = cache:get_children(manifest, stat)
        assert.are.equal(2, vim.tbl_count(ids))
        assert.is_true(ids.a and ids.b)

        -- array form is accepted too
        cache:put_children(manifest, stat, { "c", "d", "" })
        local from_array = cache:get_children(manifest, stat)
        assert.are.equal(2, vim.tbl_count(from_array))
        assert.is_true(from_array.c and from_array.d)
    end)

    it("restores child ids from disk after a reload", function()
        local manifest, stat = write_manifest("subsessions.json")
        local cache = HistoryCache.load(sessions_dir)
        cache:put_children(manifest, stat, { b = true, a = true })
        assert.is_true(cache:is_dirty())
        assert.is_true(cache:save())

        HistoryCache._reset()
        local reloaded = HistoryCache.load(sessions_dir)
        local ids = reloaded:get_children(manifest, stat)
        assert.are.equal(2, vim.tbl_count(ids))
        assert.is_true(ids.a and ids.b)
        -- the answer is a copy: mutating it cannot corrupt the cache
        ids.a = nil
        assert.is_true(reloaded:get_children(manifest, stat).a)

        -- persisted as a sorted id array, not as an object keyed by id
        local payload = read_cache()
        assert.are.equal(manifest, payload.children.manifest)
        assert.are.equal(5, #payload.children.fp)
        assert.are.same({ "a", "b" }, payload.children.ids)
    end)

    it("misses the child cache when the manifest changed", function()
        local manifest, stat = write_manifest("subsessions.json")
        local cache = HistoryCache.load(sessions_dir)
        cache:put_children(manifest, stat, { a = true })
        assert.is_not_nil(cache:get_children(manifest, stat))

        -- Appending a row changes size + mtime + ctime.
        local f = assert(io.open(manifest, "a"))
        f:write(vim.json.encode({ b = { parent_id = "p" } }) .. "\n")
        f:close()
        assert.is_nil(cache:get_children(manifest, assert(HistoryCache.stat(manifest))))
        -- no stat, no answer: the fingerprint is the only validity proof
        assert.is_nil(cache:get_children(manifest, nil))
    end)

    it("never serves one manifest's child ids for another", function()
        local manifest, stat = write_manifest("subsessions.json")
        local other = write_manifest("other.json")
        local cache = HistoryCache.load(sessions_dir)
        cache:put_children(manifest, stat, { a = true })
        assert.is_nil(cache:get_children(other, stat))
    end)

    it("tolerates a malformed or absent children section", function()
        write_session(sessions_dir, "m1")
        History.list()
        assert.are.equal(1, #parsed)

        local mutations = {
            function(payload)
                payload.children = nil -- a cache written before child ids existed
            end,
            function(payload)
                payload.children = "nope"
            end,
            function(payload)
                payload.children = { manifest = 7, fp = { 1, 2, 3, 4, 5 } }
            end,
            function(payload)
                payload.children = { manifest = sessions_dir .. "/m.json", fp = { 1, 2 } }
            end,
        }
        for _, mutate in ipairs(mutations) do
            rewrite_cache(mutate)
            parsed = {}
            -- the entries still load: a broken children section loses only itself
            assert.are.equal(1, #History.list())
            assert.are.equal(0, #parsed)
        end
    end)

    it("keeps child ids when the entry list is pruned", function()
        local manifest, stat = write_manifest("subsessions.json")
        write_session(sessions_dir, "p1")
        assert.are.equal(1, #History.list())

        local cache = HistoryCache.load(sessions_dir)
        cache:put_children(manifest, stat, { b = true, a = true })
        cache:prune({}) -- every transcript file disappeared
        assert.is_true(cache:save())

        HistoryCache._reset()
        local reloaded = HistoryCache.load(sessions_dir)
        assert.is_true(reloaded:get_children(manifest, stat).a)
        local payload = read_cache()
        assert.are.equal(0, vim.tbl_count(payload.entries or {}))
        assert.are.same({ "a", "b" }, payload.children.ids)
    end)
end)
