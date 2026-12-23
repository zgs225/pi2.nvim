--- Tests for the shared @-mention / /command matching logic (pi.completion).

describe("completion matcher", function()
    local Matcher = require("pi.completion")
    local FilesCache = require("pi.cache.files")
    local CommandsCache = require("pi.cache.commands")

    local orig_list = FilesCache.list
    local orig_commands_list = CommandsCache.list

    --- Install a fixed project file list for complete_files.
    ---@param files string[]
    local function with_files(files)
        FilesCache.list = function()
            return files
        end
    end

    --- Install a fixed command list for complete_commands and CommandsCache.match.
    ---@param commands pi.SlashCommand[]
    local function with_commands(commands)
        CommandsCache.list = function()
            return commands
        end
        CommandsCache.set(commands)
    end

    --- Run complete_files and collect (path|dir, kind, is_fuzzy) tuples.
    ---@param prefix string
    ---@return table[] { [1]=path, [2]=kind, [3]=is_fuzzy }
    local function run_files(prefix)
        local out = {}
        Matcher.complete_files(prefix, function(path, kind, is_fuzzy)
            out[#out + 1] = { path, kind, is_fuzzy }
            return { path = path }
        end)
        return out
    end

    after_each(function()
        FilesCache.list = orig_list
        CommandsCache.list = orig_commands_list
        CommandsCache.invalidate()
        -- Config is read at call time (G20); specs that flip a completion knob
        -- must not leak it into the next example.
        require("pi.config").setup({})
    end)

    describe("fuzzy_match", function()
        it("matches subsequences in order", function()
            assert.True(Matcher.fuzzy_match("abc", "aXbXc"))
            assert.True(Matcher.fuzzy_match("abc", "abc"))
            assert.False(Matcher.fuzzy_match("abc", "acb"))
            assert.False(Matcher.fuzzy_match("abc", "ab"))
        end)

        it("is case-insensitive on both sides", function()
            assert.True(Matcher.fuzzy_match("ABC", "axbxc"))
            assert.True(Matcher.fuzzy_match("abc", "AXBXC"))
        end)
    end)

    describe("complete_files", function()
        it("empty prefix lists top-level dirs (collapsed) and files", function()
            with_files({ "lua/pi/init.lua", "lua/pi/config.lua", "README.md", "a/b/c.txt" })
            local got = run_files("")
            assert.same({
                { "lua/", "dir", false },
                { "README.md", "file", false },
                { "a/", "dir", false },
            }, got)
        end)

        it("prefix matches are case-sensitive; fuzzy pass still catches other cases", function()
            with_files({ "lua/pi/init.lua", "lua/pi/config.lua", "luax.txt", "LUA/upper.txt" })
            local got = run_files("lua")
            assert.same({
                { "lua/", "dir", false }, -- prefix (case-sensitive), collapsed
                { "luax.txt", "file", false }, -- prefix
                { "LUA/upper.txt", "file", true }, -- fuzzy, case-insensitive
            }, got)
        end)

        it("collapses directories relative to the typed prefix", function()
            with_files({ "lua/pi/init.lua", "lua/pi/config.lua", "lua/other/x.lua" })
            local got = run_files("lua/")
            assert.same({
                { "lua/pi/", "dir", false },
                { "lua/other/", "dir", false },
            }, got)
        end)

        it("fuzzy pass is case-insensitive, skips prefix matches, comes last", function()
            with_files({ "src/main2.lua", "main.lua", "docs/MAIN.md", "src/util.lua" })
            local got = run_files("main")
            assert.same({
                { "main.lua", "file", false }, -- prefix match first
                -- Fuzzy matches are ranked, not scan-ordered: both name hits
                -- score the same, so the shorter path wins.
                { "docs/MAIN.md", "file", true }, -- fuzzy, case-insensitive
                { "src/main2.lua", "file", true }, -- fuzzy
            }, got)
        end)

        it("fuzzy results are capped to the best 100", function()
            local files = {}
            for i = 1, 250 do
                files[i] = string.format("dir%03d/needle_%03d.txt", i, i)
            end
            with_files(files)
            local got = run_files("needle")
            local fuzzy = 0
            for _, item in ipairs(got) do
                if item[3] then
                    fuzzy = fuzzy + 1
                end
            end
            assert.same(100, fuzzy)
            -- Every candidate scores the same, so the ranking's tie-break
            -- decides: the best 100 are kept (dir001..dir100) and the worst are
            -- dropped, instead of the scan being cut off at the 100th hit.
            assert.same({ "dir001/needle_001.txt", "file", true }, got[1])
            assert.same({ "dir100/needle_100.txt", "file", true }, got[100])
            local kept = {}
            for _, item in ipairs(got) do
                kept[item[1]] = true
            end
            assert.is_nil(kept["dir101/needle_101.txt"])
            assert.is_nil(kept["dir250/needle_250.txt"])
        end)

        it("lowered-path memo follows cache identity", function()
            -- Same table identity: second call reuses memoized lowercase
            -- paths (behavior identical).
            local files = { "Foo/BAR.txt" }
            with_files(files)
            assert.same({ { "Foo/BAR.txt", "file", true } }, run_files("bar"))
            assert.same({ { "Foo/BAR.txt", "file", true } }, run_files("bar"))
        end)

        it("a trailing-slash query lists directories before files", function()
            -- Collection order is file, dir, file today; dir-first reorders only
            -- the pass-1 block, and only for a trailing-slash query.
            with_files({ "lua/init.lua", "lua/pi/init.lua", "lua/util.lua" })
            assert.same({
                { "lua/pi/", "dir", false },
                { "lua/init.lua", "file", false },
                { "lua/util.lua", "file", false },
            }, run_files("lua/"))
        end)

        it("dir_first = false keeps the collection order byte-identical", function()
            with_files({ "lua/init.lua", "lua/pi/init.lua", "lua/util.lua" })
            require("pi.config").options.completion.dir_first = false
            assert.same({
                { "lua/init.lua", "file", false },
                { "lua/pi/", "dir", false },
                { "lua/util.lua", "file", false },
            }, run_files("lua/"))
        end)

        it("a prefix without a trailing slash keeps collection order", function()
            with_files({ "luax.txt", "lua/pi/init.lua" })
            assert.same({
                { "luax.txt", "file", false },
                { "lua/", "dir", false },
            }, run_files("lua"))
        end)

        it("keeps the fuzzy pass for a trailing-slash query", function()
            with_files({ "pi/sub/x.lua", "lua/pi/init.lua" })
            local got = {}
            Matcher.complete_files("pi/", function(path, kind, is_fuzzy, ctx)
                got[#got + 1] = { path, kind, is_fuzzy, ctx }
                return { path = path }
            end)
            assert.same({
                { "pi/sub/", "dir", false, { dir_first = true, label = "sub/", detail = "pi/" } },
                -- Fuzzy items keep the full path as their label, no detail,
                -- and carry their rank score (pass-1 items leave it nil).
                {
                    "lua/pi/init.lua",
                    "file",
                    true,
                    { dir_first = true, label = "lua/pi/init.lua", detail = nil, score = 72 },
                },
            }, got)
        end)

        it("passes compact labels and their consumed prefix as ctx", function()
            with_files({ "lua/pi/init.lua", "lua/other/x.lua" })
            local got = {}
            Matcher.complete_files("lua/", function(path, _kind, _is_fuzzy, ctx)
                got[#got + 1] = { path, ctx }
                return { path = path }
            end)
            assert.same({
                { "lua/pi/", { dir_first = true, label = "pi/", detail = "lua/" } },
                { "lua/other/", { dir_first = true, label = "other/", detail = "lua/" } },
            }, got)
        end)

        it("ctx.dir_first is false without a trailing slash and top-level labels drop nothing", function()
            with_files({ "luax.txt", "lua/pi/init.lua" })
            local got = {}
            Matcher.complete_files("lua", function(path, _kind, _is_fuzzy, ctx)
                got[#got + 1] = { path, ctx }
                return { path = path }
            end)
            assert.same({
                { "luax.txt", { dir_first = false, label = "luax.txt", detail = nil } },
                { "lua/", { dir_first = false, label = "lua/", detail = nil } },
            }, got)
        end)

        it("compact_paths = false labels every pass-1 item with the full path", function()
            with_files({ "lua/pi/init.lua" })
            require("pi.config").setup({ completion = { compact_paths = false } })
            local got = {}
            Matcher.complete_files("lua/", function(path, _kind, _is_fuzzy, ctx)
                got[#got + 1] = { path, ctx }
                return { path = path }
            end)
            assert.same({
                { "lua/pi/", { dir_first = true, label = "lua/pi/", detail = nil } },
            }, got)
        end)
    end)

    describe("complete_commands", function()
        ---@type pi.SlashCommand[]
        local commands = {
            { name = "help", description = "show help", source = "prompt" },
            { name = "compact", description = "compact", source = "extension" },
            { name = "skill:deploy-helper", description = "deploy", source = "skill" },
        }

        --- Run complete_commands and collect (name, is_fuzzy) tuples.
        ---@param prefix string
        ---@return table[]
        local function run_commands(prefix)
            local out = {}
            Matcher.complete_commands(prefix, function(cmd, is_fuzzy)
                out[#out + 1] = { cmd.name, is_fuzzy }
                return { name = cmd.name }
            end)
            return out
        end

        it("empty prefix lists backend commands then the local ones", function()
            with_commands(commands)
            assert.same({
                { "help", false },
                { "compact", false },
                { "skill:deploy-helper", false },
                { "new", false },
                { "tree", false },
                { "fork", false },
                { "clone", false },
                { "loop", false },
            }, run_commands(""))
        end)

        it("prefix-matches every local command with an empty backend cache", function()
            with_commands({})
            assert.same({ { "new", false } }, run_commands("new"))
            assert.same({ { "tree", false } }, run_commands("tre"))
            assert.same({ { "fork", false } }, run_commands("for"))
            assert.same({ { "clone", false } }, run_commands("clo"))
            assert.same({ { "loop", false } }, run_commands("loo"))
        end)

        it("prefix matches local commands case-insensitively", function()
            with_commands({})
            assert.same({ { "new", false } }, run_commands("NEW"))
            assert.same({ { "tree", false } }, run_commands("TRE"))
            assert.same({ { "fork", false } }, run_commands("FOR"))
            assert.same({ { "clone", false } }, run_commands("CLO"))
            assert.same({ { "loop", false } }, run_commands("LOO"))
        end)

        it("fuzzy-matches local commands case-insensitively", function()
            with_commands({})
            assert.same({ { "new", true } }, run_commands("ew"))
            assert.same({ { "new", true } }, run_commands("EW"))
            assert.same({ { "tree", true } }, run_commands("tee"))
            assert.same({ { "fork", true } }, run_commands("fk"))
            assert.same({ { "clone", true } }, run_commands("cne"))
            assert.same({ { "loop", true } }, run_commands("lp"))
        end)

        it("a short ambiguous prefix puts prefix matches before fuzzy ones", function()
            with_commands({})
            -- "l" prefixes "loop" and (case-insensitively) fuzzes "clone".
            assert.same({ { "loop", false }, { "clone", true } }, run_commands("l"))
        end)

        it("dedupes same-name backend commands in favor of the backend entry", function()
            with_commands({
                { name = "loop", description = "backend loop", source = "extension" },
                { name = "tree", description = "backend tree", source = "extension" },
            })
            local function run_detailed(prefix)
                local out = {}
                Matcher.complete_commands(prefix, function(cmd, is_fuzzy)
                    out[#out + 1] = {
                        name = cmd.name,
                        description = cmd.description,
                        source = cmd.source,
                        is_fuzzy = is_fuzzy,
                    }
                    return { name = cmd.name }
                end)
                return out
            end
            for _, case in ipairs({
                { prefix = "loo", name = "loop", description = "backend loop" },
                { prefix = "tre", name = "tree", description = "backend tree" },
            }) do
                assert.same({
                    {
                        name = case.name,
                        description = case.description,
                        source = "extension",
                        is_fuzzy = false,
                    },
                }, run_detailed(case.prefix))
            end
            assert.same({
                {
                    name = "loop",
                    description = "backend loop",
                    source = "extension",
                    is_fuzzy = true,
                },
            }, run_detailed("lp"))
            -- The empty prefix keeps the backend entries first and appends only
            -- the locals the backend does not shadow.
            assert.same(
                {
                    { name = "loop", source = "extension", is_fuzzy = false },
                    { name = "tree", source = "extension", is_fuzzy = false },
                    { name = "new", source = "local", is_fuzzy = false },
                    { name = "fork", source = "local", is_fuzzy = false },
                    { name = "clone", source = "local", is_fuzzy = false },
                },
                (function()
                    local out = {}
                    for _, cmd in ipairs(run_detailed("")) do
                        out[#out + 1] = { name = cmd.name, source = cmd.source, is_fuzzy = cmd.is_fuzzy }
                    end
                    return out
                end)()
            )
        end)

        it("prefix matches on name and skill short name, case-insensitive", function()
            with_commands(commands)
            assert.same({ { "compact", false } }, run_commands("COM"))
            assert.same({ { "skill:deploy-helper", false } }, run_commands("dep"))
        end)

        it("fuzzy matches on full name", function()
            with_commands(commands)
            -- c(1)..m(4)..p(6) in "compact"; no other command contains a c.
            assert.same({ { "compact", true } }, run_commands("cmp"))
        end)

        it("prefix matches come before fuzzy matches", function()
            with_commands(commands)
            -- "he" prefixes "help" and fuzzes "skill:deploy-helper" (h..e).
            assert.same({
                { "help", false },
                { "skill:deploy-helper", true },
            }, run_commands("he"))
        end)
    end)

    describe("CommandsCache.match", function()
        it("includes every built-in local command", function()
            with_commands({})
            assert.same({
                {
                    name = "new",
                    description = "Start a fresh conversation",
                    source = "local",
                },
                {
                    name = "tree",
                    description = "Open the session tree navigator",
                    source = "local",
                },
                {
                    name = "fork",
                    description = "Fork a new session from a past user message",
                    source = "local",
                },
                {
                    name = "clone",
                    description = "Clone the current branch into a new session",
                    source = "local",
                },
                {
                    name = "loop",
                    description = "Start a timed loop (opens a form without arguments)",
                    source = "local",
                },
            }, CommandsCache.match(""))
        end)

        it("matches local commands case-insensitively", function()
            with_commands({})
            for name, prefix in pairs({ new = "NE", tree = "Tre", fork = "FOR", clone = "Clo", loop = "LO" }) do
                local matches = CommandsCache.match(prefix)
                assert.are.equal(1, #matches)
                assert.are.equal(name, matches[1].name)
                assert.are.equal("local", matches[1].source)
                assert.is_truthy(matches[1].description)
            end
        end)

        it("dedupes same-name backend commands in favor of the backend entry", function()
            with_commands({
                { name = "loop", description = "backend loop", source = "extension" },
                { name = "tree", description = "backend tree", source = "extension" },
            })
            local expected_loop = {
                { name = "loop", description = "backend loop", source = "extension" },
            }
            assert.same(expected_loop, CommandsCache.match("loop"))
            assert.same(expected_loop, CommandsCache.match("LO"))
            -- /tree falls back to the bundled extension's backend entry.
            assert.same(
                { { name = "tree", description = "backend tree", source = "extension" } },
                CommandsCache.match("tree")
            )
            assert.same({
                { name = "loop", description = "backend loop", source = "extension" },
                { name = "tree", description = "backend tree", source = "extension" },
                { name = "new", description = "Start a fresh conversation", source = "local" },
                { name = "fork", description = "Fork a new session from a past user message", source = "local" },
                { name = "clone", description = "Clone the current branch into a new session", source = "local" },
            }, CommandsCache.match(""))
        end)
    end)
end)

describe(":PiLoop command completion", function()
    local start_options = { "cron=", "at=", "tz=", "max=", "for=", "until=", "pace=", "context=" }

    before_each(function()
        if vim.fn.exists(":PiLoop") ~= 2 then
            require("pi.commands").setup()
        end
    end)

    it("offers start option prefixes after start and a partial option", function()
        assert.same(start_options, vim.fn.getcompletion("PiLoop start ", "cmdline"))
        assert.same(start_options, vim.fn.getcompletion("PiLoop start 5m ", "cmdline"))
        assert.same({ "cron=" }, vim.fn.getcompletion("PiLoop start cr", "cmdline"))
        assert.same({ "tz=" }, vim.fn.getcompletion("PiLoop start tz", "cmdline"))
        assert.same({ "pace=" }, vim.fn.getcompletion("PiLoop start pace", "cmdline"))
    end)

    it("keeps quoting cron/tz values with spaces from breaking option completion", function()
        assert.same(start_options, vim.fn.getcompletion('PiLoop start cron="0 9 * * *" ', "cmdline"))
        assert.same(start_options, vim.fn.getcompletion("PiLoop start cron='0 9 * * *' ", "cmdline"))
        assert.same(start_options, vim.fn.getcompletion('PiLoop start cron="0 9 * * *" tz=UTC ', "cmdline"))
        assert.same(start_options, vim.fn.getcompletion('PiLoop start cron="0 9 * * *" tz="Asia/Shanghai" ', "cmdline"))
        assert.same({ "tz=" }, vim.fn.getcompletion('PiLoop start cron="0 9 * * *" tz', "cmdline"))
    end)

    it("stops option completion inside an unclosed quote or after prompt text", function()
        assert.same({}, vim.fn.getcompletion('PiLoop start cron="0 9 *', "cmdline"))
        assert.same({}, vim.fn.getcompletion('PiLoop start cron="0 9 * * * ', "cmdline"))
        assert.same({}, vim.fn.getcompletion("PiLoop start run the test ", "cmdline"))
    end)

    it("keeps subcommand completion working", function()
        assert.same(
            { "start", "form", "list", "status", "pause", "resume", "run", "stop", "console" },
            vim.fn.getcompletion("PiLoop ", "cmdline")
        )
        assert.same({ "start", "status", "stop" }, vim.fn.getcompletion("PiLoop st", "cmdline"))
    end)
end)
