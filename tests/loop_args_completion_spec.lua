--- Tests for `/loop` prompt argument completion across the shared module,
--- the blink.cmp source and the completefunc fallback.

describe("loop argument completion", function()
    local Config = require("pi.config")
    local FilesCache = require("pi.cache.files")
    local CommandsCache = require("pi.cache.commands")
    local Providers = require("pi.mention_providers")
    local Manager = require("pi.sessions.manager")
    local Loop = require("pi.loop")
    local LoopArgs = require("pi.completion.loop_args")
    local Blink = require("pi.completion.blink")
    local Omnifunc = require("pi.completion.omnifunc")

    local Kinds = vim.lsp.protocol.CompletionItemKind

    local orig_files = FilesCache.list
    local orig_commands = CommandsCache.list
    local orig_providers = Providers.list
    local orig_manager_get = Manager.get
    local orig_loop_list = Loop.list

    --- Run the shared `/loop` argument completion for a prefix.
    ---@param before string
    ---@return pi.LoopArgCompletion?
    local function complete(before)
        return LoopArgs.complete(before)
    end

    --- Candidate labels in returned order.
    ---@param items pi.LoopArgCandidate[]
    ---@return string[]
    local function labels(items)
        local out = {}
        for _, item in ipairs(items) do
            out[#out + 1] = item.label
        end
        return out
    end

    --- Candidate labels in an inclusive index range.
    ---@param items pi.LoopArgCandidate[]
    ---@param first integer
    ---@param last integer
    ---@return string[]
    local function labels_slice(items, first, last)
        local out = {}
        for i = first, last do
            out[#out + 1] = items[i].label
        end
        return out
    end

    --- Find one candidate by its label.
    ---@param items pi.LoopArgCandidate[]
    ---@param label string
    ---@return pi.LoopArgCandidate?
    local function find_item(items, label)
        for _, item in ipairs(items) do
            if item.label == label then
                return item
            end
        end
        return nil
    end

    --- Count candidates carrying a label.
    ---@param items pi.LoopArgCandidate[]
    ---@param label string
    ---@return integer
    local function count_label(items, label)
        local n = 0
        for _, item in ipairs(items) do
            if item.label == label then
                n = n + 1
            end
        end
        return n
    end

    --- Install a fixed project file list.
    ---@param files string[]
    local function with_files(files)
        FilesCache.list = function()
            return files
        end
    end

    --- Install a fixed @mention provider list.
    ---@param providers pi.MentionProvider[]
    local function with_providers(providers)
        Providers.list = function()
            return providers
        end
    end

    --- Install a fixed slash-command list.
    ---@param commands pi.SlashCommand[]
    local function with_commands(commands)
        CommandsCache.list = function()
            return commands
        end
    end

    --- Stub the current session and its loop list.
    ---@param loops table[]
    local function with_loops(loops)
        local expected_session = { stub_session = true }
        Manager.get = function()
            return expected_session
        end
        Loop.list = function(session)
            assert.are.equal(expected_session, session)
            return loops
        end
    end

    local sample_loops = {
        { id = "a1b2c3d4", state = "waiting", interval_ms = 600000, prompt = "check build" },
        { id = "b2c3d4e5", state = "running", cron = "0 9 * * 1-5", prompt = "weekday report" },
    }

    after_each(function()
        FilesCache.list = orig_files
        CommandsCache.list = orig_commands
        Providers.list = orig_providers
        Manager.get = orig_manager_get
        Loop.list = orig_loop_list
        Config.setup({})
    end)

    describe("complete(): trigger boundaries", function()
        it("returns nil outside /loop prompt argument positions", function()
            local nil_cases = {
                "not /loop ",
                "/loop",
                "/loopx ",
                "/loop 10m fix",
                "/loop fix",
                "/loop foo=bar",
                '/loop "',
                "/loop 10m fix @foo",
                '/loop until="check @fi',
                '/loop until="a b" ',
            }
            for _, before in ipairs(nil_cases) do
                assert.is_nil(complete(before), ("expected nil for %q"):format(before))
            end
        end)

        it("does not enable quote grouping after a second = in an option token", function()
            assert.is_nil(complete('/loop cron=foo="0 9'))
        end)

        it("returns a completion at /loop with a trailing space", function()
            local completion = complete("/loop ")
            assert.is_not_nil(completion)
            assert.is_true(#completion.items > 0)
            assert.are.equal(6, completion.start_col)
            assert.are.equal(6, completion.end_col)
            assert.are.equal(#"/loop ", completion.end_col)
        end)

        it("returns an empty completion (not nil) for completed or blocked slots", function()
            local cases = {
                { before = "/loop until=", start_col = 12, end_col = 12 },
                { before = "/loop until=foo", start_col = 12, end_col = 15 },
                { before = "/loop list ", start_col = 11, end_col = 11 },
                { before = "/loop status a b ", start_col = 17, end_col = 17 },
                { before = '/loop cron="0 9 * * 1-5"', start_col = 12, end_col = 24 },
                { before = '/loop context="fresh"', start_col = 15, end_col = 21 },
            }
            for _, case in ipairs(cases) do
                local completion = complete(case.before)
                assert.is_not_nil(completion, ("expected completion for %q"):format(case.before))
                assert.same({}, completion.items, ("expected empty items for %q"):format(case.before))
                assert.are.equal(case.start_col, completion.start_col, case.before)
                assert.are.equal(case.end_col, completion.end_col, case.before)
                assert.are.equal(#case.before, completion.end_col, case.before)
            end
        end)
    end)

    describe("complete(): first-token candidates", function()
        it("offers options, duration presets and management subcommands in order", function()
            local completion = complete("/loop ")
            assert.is_not_nil(completion)
            local items = completion.items
            assert.are.equal(24, #items)
            assert.same(
                { "cron=", "at=", "tz=", "max=", "for=", "until=", "pace=", "context=" },
                labels_slice(items, 1, 8)
            )
            assert.same({ "1m", "5m", "10m", "15m", "30m", "1h", "2h", "6h", "12h", "1d" }, labels_slice(items, 9, 18))
            assert.same({ "list", "status", "pause", "resume", "run", "stop" }, labels_slice(items, 19, 24))
            for i = 1, 8 do
                assert.are.equal("option", items[i].kind)
            end
            for i = 9, 18 do
                assert.are.equal("duration", items[i].kind)
            end
            for i = 19, 24 do
                assert.are.equal("subcommand", items[i].kind)
            end
            for _, item in ipairs(items) do
                assert.is_truthy(#item.description > 0, ("empty description for %q"):format(item.label))
            end
            local default_item = find_item(items, "10m")
            assert.is_not_nil(default_item)
            assert.is_truthy(default_item.description:find("(default)", 1, true))
        end)

        it("filters first-token candidates by prefix case-insensitively", function()
            local cases = {
                { before = "/loop pa", expected = { "pace=", "pause" } },
                { before = "/loop PA", expected = { "pace=", "pause" } },
                { before = "/loop st", expected = { "status", "stop" } },
                { before = "/loop co", expected = { "context=" } },
            }
            for _, case in ipairs(cases) do
                local completion = complete(case.before)
                assert.is_not_nil(completion, case.before)
                assert.same(case.expected, labels(completion.items), case.before)
                assert.are.equal(6, completion.start_col, case.before)
                assert.are.equal(#case.before, completion.end_col, case.before)
                for _, item in ipairs(completion.items) do
                    assert.is_truthy(#item.description > 0, ("empty description for %q"):format(item.label))
                end
            end
        end)
    end)

    describe("complete(): interval durations", function()
        it("expands 5 into 5s/5m/5h/5d with a single 5m", function()
            local completion = complete("/loop 5")
            assert.is_not_nil(completion)
            assert.are.equal(6, completion.start_col)
            assert.are.equal(7, completion.end_col)
            assert.are.equal(4, #completion.items)
            for _, value in ipairs({ "5s", "5m", "5h", "5d" }) do
                assert.are.equal(1, count_label(completion.items, value))
            end
            for _, item in ipairs(completion.items) do
                assert.are.equal("duration", item.kind)
                assert.is_truthy(#item.description > 0)
            end
        end)

        it("expands 10 without duplicating 10m and marks it as the default", function()
            local completion = complete("/loop 10")
            assert.is_not_nil(completion)
            assert.are.equal(4, #completion.items)
            for _, value in ipairs({ "10s", "10m", "10h", "10d" }) do
                assert.are.equal(1, count_label(completion.items, value))
            end
            local ten = find_item(completion.items, "10m")
            assert.is_not_nil(ten)
            assert.is_truthy(ten.description:find("(default)", 1, true))
        end)

        it("stops durations and schedule conflicts after an interval but keeps remaining options", function()
            local completion = complete("/loop 10m ")
            assert.is_not_nil(completion)
            assert.same({ "max=", "for=", "until=", "pace=", "context=" }, labels(completion.items))
            assert.is_nil(find_item(completion.items, "cron="))
            assert.is_nil(find_item(completion.items, "at="))
            assert.is_nil(find_item(completion.items, "tz="))
            for _, item in ipairs(completion.items) do
                assert.are_not.equal("duration", item.kind)
            end
        end)

        it("reads loop.default_interval_ms at call time", function()
            Config.setup({ loop = { default_interval_ms = 1200000 } })
            local completion = complete("/loop ")
            assert.is_not_nil(completion)
            local twenty = find_item(completion.items, "20m")
            assert.is_not_nil(twenty)
            assert.are.equal("duration", twenty.kind)
            assert.is_truthy(twenty.description:find("(default)", 1, true))
            local ten = find_item(completion.items, "10m")
            assert.is_not_nil(ten)
            assert.is_nil(ten.description:find("(default)", 1, true))
        end)

        it("formats fractional-second defaults precisely within the 1m floor", function()
            Config.setup({ loop = { default_interval_ms = 61234 } })
            local completion = complete("/loop ")
            assert.is_not_nil(completion)
            local item = find_item(completion.items, "61.234s")
            assert.is_not_nil(item)
            assert.are.equal("duration", item.kind)
            assert.is_truthy(item.description:find("(default)", 1, true))
            local opts, err = Loop.parse_start_args("61.234s")
            assert.is_nil(err)
            assert.is_not_nil(opts)
            assert.are.equal(61234, opts.interval_ms)

            -- Values below Loop.MIN_INTERVAL_MS (60s) clamp to 1m in both paths.
            Config.setup({ loop = { default_interval_ms = 12345 } })
            local clamped = complete("/loop ")
            assert.is_not_nil(clamped)
            local one_min = find_item(clamped.items, "1m")
            assert.is_not_nil(one_min)
            assert.is_truthy(one_min.description:find("(default)", 1, true))
            assert.is_nil(find_item(clamped.items, "12.345s"))
            local clamped_opts, clamped_err = Loop.parse_start_args("12.345s")
            assert.is_nil(clamped_err)
            assert.is_not_nil(clamped_opts)
            assert.are.equal(60000, clamped_opts.interval_ms)
        end)
    end)

    describe("complete(): used and conflicting options", function()
        it("drops max= and durations after 10m max=3", function()
            local completion = complete("/loop 10m max=3 ")
            assert.is_not_nil(completion)
            assert.same({ "for=", "until=", "pace=", "context=" }, labels(completion.items))
            assert.is_nil(find_item(completion.items, "max="))
            assert.is_nil(find_item(completion.items, "cron="))
            assert.is_nil(find_item(completion.items, "at="))
            assert.is_nil(find_item(completion.items, "tz="))
            for _, item in ipairs(completion.items) do
                assert.are_not.equal("duration", item.kind)
            end
        end)

        it("drops max= but keeps interval durations after max=3", function()
            local completion = complete("/loop max=3 ")
            assert.is_not_nil(completion)
            assert.is_nil(find_item(completion.items, "max="))
            local ten = find_item(completion.items, "10m")
            assert.is_not_nil(ten)
            assert.are.equal("duration", ten.kind)
        end)

        it("blocks cron/at/interval after cron is chosen", function()
            local completion = complete('/loop cron="0 9 * * 1-5" ')
            assert.is_not_nil(completion)
            assert.same({ "tz=", "max=", "for=", "until=", "pace=", "context=" }, labels(completion.items))
            assert.is_nil(find_item(completion.items, "cron="))
            assert.is_nil(find_item(completion.items, "at="))
            for _, item in ipairs(completion.items) do
                assert.are_not.equal("duration", item.kind)
            end
        end)

        it("offers interval durations but blocks schedule conflicts after pace=auto", function()
            local completion = complete("/loop pace=auto ")
            assert.is_not_nil(completion)
            assert.is_nil(find_item(completion.items, "cron="))
            assert.is_nil(find_item(completion.items, "at="))
            assert.is_nil(find_item(completion.items, "tz="))
            assert.is_nil(find_item(completion.items, "pace="))
            local durations = 0
            for _, item in ipairs(completion.items) do
                if item.kind == "duration" then
                    durations = durations + 1
                end
            end
            assert.are.equal(10, durations)
            local ten = find_item(completion.items, "10m")
            assert.is_not_nil(ten)
            assert.are.equal("duration", ten.kind)
            assert.is_not_nil(find_item(completion.items, "max="))
            assert.is_not_nil(find_item(completion.items, "for="))
            assert.is_not_nil(find_item(completion.items, "until="))
            assert.is_not_nil(find_item(completion.items, "context="))
        end)

        it("blocks durations and schedule conflicts once pace=auto has an interval", function()
            local completion = complete("/loop pace=auto 5m ")
            assert.is_not_nil(completion)
            assert.same({ "max=", "for=", "until=", "context=" }, labels(completion.items))
        end)

        it("blocks cron/at and durations after at is chosen", function()
            local completion = complete("/loop at=09:30 ")
            assert.is_not_nil(completion)
            assert.same({ "tz=", "max=", "for=", "until=", "pace=", "context=" }, labels(completion.items))
            assert.is_nil(find_item(completion.items, "cron="))
            assert.is_nil(find_item(completion.items, "at="))
            for _, item in ipairs(completion.items) do
                assert.are_not.equal("duration", item.kind)
            end
        end)

        it("keeps cron=/at= but drops durations and pace=auto after tz is set first", function()
            for _, before in ipairs({ "/loop tz=UTC ", "/loop tz= " }) do
                local completion = complete(before)
                assert.is_not_nil(completion, before)
                assert.same(
                    { "cron=", "at=", "max=", "for=", "until=", "pace=", "context=" },
                    labels(completion.items),
                    before
                )
                assert.is_nil(find_item(completion.items, "tz="), before)
                for _, item in ipairs(completion.items) do
                    assert.are_not.equal("duration", item.kind, before)
                end
            end
            local pace = complete("/loop tz=UTC pace=")
            assert.is_not_nil(pace)
            assert.same({ "fixed" }, labels(pace.items))
            assert.are.equal("value", pace.items[1].kind)
        end)

        it("returns empty completions for repeated or conflicting key= value slots", function()
            local empty_cases = {
                "/loop max=3 max=",
                '/loop cron="0 9 * * 1-5" at=',
                "/loop 10m cron=",
                "/loop tz=UTC tz=",
                "/loop pace=auto cron=",
            }
            for _, before in ipairs(empty_cases) do
                local completion = complete(before)
                assert.is_not_nil(completion, before)
                assert.same({}, completion.items, before)
                assert.are.equal(#before, completion.end_col, before)
            end
            local pace = complete("/loop tz=UTC pace=")
            assert.is_not_nil(pace)
            assert.same({ "fixed" }, labels(pace.items))
            local at = complete("/loop tz=UTC at=09")
            assert.is_not_nil(at)
            assert.same({ "09:00", "09:30" }, labels(at.items))
            assert.are.equal("value", at.items[1].kind)
            assert.are.equal(#"/loop tz=UTC at=09", at.end_col)
        end)
    end)

    describe("complete(): context= values and coexistence", function()
        it("completes fresh/reuse values with descriptions and start_col", function()
            local completion = complete("/loop context=")
            assert.is_not_nil(completion)
            assert.are.equal(14, completion.start_col)
            assert.are.equal(14, completion.end_col)
            assert.same({ "fresh", "reuse" }, labels(completion.items))
            for _, item in ipairs(completion.items) do
                assert.are.equal("value", item.kind)
                assert.is_truthy(#item.description > 0)
            end
            local fresh = find_item(completion.items, "fresh")
            assert.is_not_nil(fresh)
            assert.is_truthy(fresh.description:find("clean", 1, true))
            local reuse = find_item(completion.items, "reuse")
            assert.is_not_nil(reuse)
            assert.is_truthy(reuse.description:find("session conversation", 1, true))
        end)

        it("filters context values by prefix case-insensitively", function()
            local cases = {
                { before = "/loop context=f", expected = { "fresh" } },
                { before = "/loop context=r", expected = { "reuse" } },
                { before = "/loop context=F", expected = { "fresh" } },
            }
            for _, case in ipairs(cases) do
                local completion = complete(case.before)
                assert.is_not_nil(completion, case.before)
                assert.same(case.expected, labels(completion.items), case.before)
                assert.are.equal(14, completion.start_col, case.before)
                assert.are.equal(#case.before, completion.end_col, case.before)
            end
        end)

        it("marks the configured default context and falls back to reuse", function()
            local default_items = complete("/loop context=").items
            local default_reuse = find_item(default_items, "reuse")
            local default_fresh = find_item(default_items, "fresh")
            assert.is_not_nil(default_reuse)
            assert.is_not_nil(default_fresh)
            assert.is_truthy(default_reuse.description:find("(default)", 1, true))
            assert.is_nil(default_fresh.description:find("(default)", 1, true))

            Config.setup({ loop = { context = "fresh" } })
            local fresh_items = complete("/loop context=").items
            local fresh = find_item(fresh_items, "fresh")
            local reuse = find_item(fresh_items, "reuse")
            assert.is_not_nil(fresh)
            assert.is_not_nil(reuse)
            assert.is_truthy(fresh.description:find("(default)", 1, true))
            assert.is_nil(reuse.description:find("(default)", 1, true))

            Config.setup({ loop = { context = "invalid" } })
            local invalid_items = complete("/loop context=").items
            local invalid_reuse = find_item(invalid_items, "reuse")
            assert.is_not_nil(invalid_reuse)
            assert.is_truthy(invalid_reuse.description:find("(default)", 1, true))

            Config.options.loop.context = nil
            local unset_items = complete("/loop context=").items
            local unset_reuse = find_item(unset_items, "reuse")
            assert.is_not_nil(unset_reuse)
            assert.is_truthy(unset_reuse.description:find("(default)", 1, true))
        end)

        it("closes quoted context values and returns empty when closed or duplicated", function()
            local quoted = complete('/loop context="f')
            assert.is_not_nil(quoted)
            assert.are.equal(15, quoted.start_col)
            assert.are.equal(16, quoted.end_col)
            assert.same({ "fresh" }, labels(quoted.items))
            assert.are.equal('fresh"', quoted.items[1].insert)
            assert.are.equal("value", quoted.items[1].kind)

            local closed = complete('/loop context="fresh"')
            assert.is_not_nil(closed)
            assert.same({}, closed.items)
            assert.are.equal(15, closed.start_col)
            assert.are.equal(21, closed.end_col)

            local duplicate = complete("/loop context=reuse context=")
            assert.is_not_nil(duplicate)
            assert.same({}, duplicate.items)
            assert.are.equal(28, duplicate.start_col)
            assert.are.equal(28, duplicate.end_col)
        end)

        it("omits used context= but coexists with interval and other options", function()
            local completion = complete("/loop context=reuse ")
            assert.is_not_nil(completion)
            assert.is_nil(find_item(completion.items, "context="))
            assert.same(
                { "cron=", "at=", "tz=", "max=", "for=", "until=", "pace=" },
                labels_slice(completion.items, 1, 7)
            )
            local ten = find_item(completion.items, "10m")
            assert.is_not_nil(ten)
            assert.are.equal("duration", ten.kind)

            local interval = complete("/loop 10m context=fresh max=3 ")
            assert.is_not_nil(interval)
            assert.same({ "for=", "until=", "pace=" }, labels(interval.items))

            local cron = complete('/loop cron="0 9 * * 1-5" context=fresh ')
            assert.is_not_nil(cron)
            assert.same({ "tz=", "max=", "for=", "until=", "pace=" }, labels(cron.items))
        end)
    end)

    describe("complete(): option values", function()
        it("completes pace values and filters case-insensitively", function()
            local completion = complete("/loop pace=")
            assert.is_not_nil(completion)
            assert.are.equal(11, completion.start_col)
            assert.are.equal(11, completion.end_col)
            assert.same({ "auto", "fixed" }, labels(completion.items))
            for _, item in ipairs(completion.items) do
                assert.are.equal("value", item.kind)
                assert.is_truthy(#item.description > 0)
            end
            local filtered = complete("/loop pace=a")
            assert.is_not_nil(filtered)
            assert.same({ "auto" }, labels(filtered.items))
            assert.are.equal(11, filtered.start_col)
            assert.are.equal(12, filtered.end_col)
        end)

        it("offers only fixed when cron is already chosen", function()
            local completion = complete('/loop cron="0 9 * * 1-5" pace=')
            assert.is_not_nil(completion)
            assert.same({ "fixed" }, labels(completion.items))
            assert.are.equal("value", completion.items[1].kind)
        end)

        it("completes at and max values", function()
            local at_completion = complete("/loop at=09")
            assert.is_not_nil(at_completion)
            assert.same({ "09:00", "09:30" }, labels(at_completion.items))
            assert.are.equal(9, at_completion.start_col)
            assert.are.equal(#"/loop at=09", at_completion.end_col)
            for _, item in ipairs(at_completion.items) do
                assert.are.equal("value", item.kind)
            end

            local max_all = complete("/loop max=")
            assert.is_not_nil(max_all)
            assert.same({ "1", "3", "5", "10", "20", "50" }, labels(max_all.items))
            assert.are.equal(10, max_all.start_col)
            assert.are.equal(10, max_all.end_col)

            local max_two = complete("/loop max=2")
            assert.is_not_nil(max_two)
            assert.same({ "20" }, labels(max_two.items))
            assert.are.equal(10, max_two.start_col)
            assert.are.equal(11, max_two.end_col)
        end)

        it("completes for= candidates with numeric expansion and valid parse", function()
            local completion = complete("/loop for=2")
            assert.is_not_nil(completion)
            assert.are.equal(10, completion.start_col)
            assert.are.equal(#"/loop for=2", completion.end_col)
            assert.are.equal(4, #completion.items)
            for _, value in ipairs({ "2s", "2m", "2h", "2d" }) do
                assert.are.equal(1, count_label(completion.items, value))
            end
            for _, item in ipairs(completion.items) do
                assert.are.equal("duration", item.kind)
                assert.is_truthy(#item.description > 0)
                local opts, err = Loop.parse_start_args("for=" .. item.insert)
                assert.is_nil(err, ("parse for=%s failed: %s"):format(item.insert, tostring(err)))
                assert.is_not_nil(opts)
            end
            local opts, err = Loop.parse_start_args("for=2h")
            assert.is_nil(err)
            assert.is_not_nil(opts)
        end)

        it("returns an empty completion for an out-of-range for= duration", function()
            local completion = complete("/loop for=31d")
            assert.is_not_nil(completion)
            assert.same({}, completion.items)
            assert.are.equal(10, completion.start_col)
            assert.are.equal(13, completion.end_col)
        end)

        it("quotes cron candidates and preserves the opening quote in quoted mode", function()
            local unquoted = complete("/loop cron=")
            assert.is_not_nil(unquoted)
            assert.are.equal(11, unquoted.start_col)
            assert.are.equal(11, unquoted.end_col)
            local quoted_labels = {
                '"*/5 * * * *"',
                '"0 * * * *"',
                '"0 9 * * 1-5"',
                '"0 0 * * *"',
                '"0 9 * * *"',
            }
            assert.same(quoted_labels, labels(unquoted.items))
            for i, item in ipairs(unquoted.items) do
                assert.are.equal(quoted_labels[i], item.insert)
                assert.are.equal("value", item.kind)
            end

            local quoted = complete('/loop cron="')
            assert.is_not_nil(quoted)
            assert.are.equal(12, quoted.start_col)
            assert.are.equal(12, quoted.end_col)
            local bare_values = { "*/5 * * * *", "0 * * * *", "0 9 * * 1-5", "0 0 * * *", "0 9 * * *" }
            assert.same(bare_values, labels(quoted.items))
            for i, item in ipairs(quoted.items) do
                assert.are.equal(bare_values[i] .. '"', item.insert)
            end

            local filtered = complete('/loop cron="0 9')
            assert.is_not_nil(filtered)
            assert.are.equal(12, filtered.start_col)
            assert.are.equal(15, filtered.end_col)
            assert.same({ "0 9 * * 1-5", "0 9 * * *" }, labels(filtered.items))
            for i, item in ipairs(filtered.items) do
                assert.are.equal(labels(filtered.items)[i] .. '"', item.insert)
            end
        end)

        it("completes tz presets and marks the configured default", function()
            local matched = complete("/loop tz=Asia/Sh")
            assert.is_not_nil(matched)
            assert.are.equal(9, matched.start_col)
            assert.are.equal(#"/loop tz=Asia/Sh", matched.end_col)
            assert.same({ "Asia/Shanghai" }, labels(matched.items))
            assert.are.equal("value", matched.items[1].kind)

            Config.setup({ loop = { cron = { default_tz = "Custom/Zone" } } })
            local custom = complete("/loop tz=")
            assert.is_not_nil(custom)
            local custom_item = find_item(custom.items, "Custom/Zone")
            assert.is_not_nil(custom_item)
            assert.is_truthy(custom_item.description:find("(default)", 1, true))
            local custom_prefix = complete("/loop tz=Custom")
            assert.is_not_nil(custom_prefix)
            assert.same({ "Custom/Zone" }, labels(custom_prefix.items))
        end)

        it("marks a preset default timezone without duplicating it", function()
            Config.setup({ loop = { cron = { default_tz = "Asia/Shanghai" } } })
            local completion = complete("/loop tz=")
            assert.is_not_nil(completion)
            assert.are.equal(1, count_label(completion.items, "Asia/Shanghai"))
            local item = find_item(completion.items, "Asia/Shanghai")
            assert.is_not_nil(item)
            assert.is_truthy(item.description:find("(default)", 1, true))
        end)

        it("completes quoted pace values and rejects quoted max", function()
            local pace = complete('/loop pace="a')
            assert.is_not_nil(pace)
            assert.are.equal(12, pace.start_col)
            assert.are.equal(13, pace.end_col)
            assert.same({ "auto" }, labels(pace.items))
            assert.are.equal('auto"', pace.items[1].insert)
            assert.are.equal("value", pace.items[1].kind)

            local max = complete('/loop max="1')
            assert.is_not_nil(max)
            assert.same({}, max.items)
            assert.are.equal(10, max.start_col)
            assert.are.equal(12, max.end_col)
        end)

        it("keeps quote grouping and closing quotes for at and tz values", function()
            local at_completion = complete('/loop at="09')
            assert.is_not_nil(at_completion)
            assert.are.equal(10, at_completion.start_col)
            assert.are.equal(12, at_completion.end_col)
            assert.same({ "09:00", "09:30" }, labels(at_completion.items))
            for _, item in ipairs(at_completion.items) do
                assert.are.equal(item.label .. '"', item.insert)
            end

            local tz_completion = complete('/loop tz="Asia/Sh')
            assert.is_not_nil(tz_completion)
            assert.are.equal(10, tz_completion.start_col)
            assert.are.equal(#'/loop tz="Asia/Sh', tz_completion.end_col)
            assert.same({ "Asia/Shanghai" }, labels(tz_completion.items))
            assert.are.equal('Asia/Shanghai"', tz_completion.items[1].insert)
        end)

        it("returns an empty completion for until values including @ mentions", function()
            local cases = {
                { before = "/loop until=", end_col = 12 },
                { before = "/loop until=@x", end_col = 14 },
            }
            for _, case in ipairs(cases) do
                local completion = complete(case.before)
                assert.is_not_nil(completion, case.before)
                assert.same({}, completion.items, case.before)
                assert.are.equal(12, completion.start_col, case.before)
                assert.are.equal(case.end_col, completion.end_col, case.before)
            end
        end)
    end)

    describe("complete(): management subcommands and loop ids", function()
        it("lists loop ids for status with state and schedule/prompt summary", function()
            with_loops(sample_loops)
            local completion = complete("/loop status ")
            assert.is_not_nil(completion)
            assert.are.equal(13, completion.start_col)
            assert.are.equal(13, completion.end_col)
            assert.same({ "a1b2c3d4", "b2c3d4e5" }, labels(completion.items))
            local first = completion.items[1]
            assert.are.equal("a1b2c3d4", first.insert)
            assert.are.equal("loop", first.kind)
            assert.are.equal("waiting · every 10m · check build", first.description)
            local second = completion.items[2]
            assert.are.equal("b2c3d4e5", second.insert)
            assert.are.equal("loop", second.kind)
            assert.are.equal("running · cron=0 9 * * 1-5 · weekday report", second.description)
        end)

        it("strips control bytes and truncates UTF-8 prompt summaries", function()
            with_loops({
                {
                    id = "cafebabe",
                    state = "waiting",
                    interval_ms = 600000,
                    prompt = string.rep("中", 30) .. "\1tail",
                },
            })
            local completion = complete("/loop status ")
            assert.is_not_nil(completion)
            assert.are.equal(1, #completion.items)
            local item = completion.items[1]
            assert.are.equal("cafebabe", item.label)
            assert.is_truthy(#item.description > 0)
            assert.is_nil(item.description:find("\1", 1, true))
            assert.is_truthy(item.description:find("...", 1, true))
            assert.are.equal("...", item.description:sub(-3))
            assert.is_nil(item.description:find("tail", 1, true))
        end)

        it("filters loop ids by prefix for pause and case-insensitively for run", function()
            with_loops(sample_loops)
            local pause = complete("/loop pause a1b2")
            assert.is_not_nil(pause)
            assert.are.equal(12, pause.start_col)
            assert.are.equal(#"/loop pause a1b2", pause.end_col)
            assert.same({ "a1b2c3d4" }, labels(pause.items))

            local run = complete("/loop run A1B2")
            assert.is_not_nil(run)
            assert.are.equal(10, run.start_col)
            assert.are.equal(#"/loop run A1B2", run.end_col)
            assert.same({ "a1b2c3d4" }, labels(run.items))
        end)

        it("returns empty items when there is no session", function()
            Manager.get = function()
                return nil
            end
            Loop.list = function()
                return sample_loops
            end
            local completion = complete("/loop status ")
            assert.is_not_nil(completion)
            assert.same({}, completion.items)
        end)

        it("returns empty items for list", function()
            with_loops(sample_loops)
            local completion = complete("/loop list ")
            assert.is_not_nil(completion)
            assert.same({}, completion.items)
        end)
    end)

    describe("complete(): candidate validity against Loop.parse_start_args", function()
        it("produces representative complete arguments that parse cleanly", function()
            local cases = {
                {
                    args = "pace=auto",
                    check = function(opts)
                        assert.are.equal("auto", opts.pace)
                    end,
                },
                {
                    args = "at=09:30",
                    check = function(opts)
                        assert.is_not_nil(opts.cron)
                    end,
                },
                {
                    args = 'cron="0 9 * * 1-5"',
                    check = function(opts)
                        assert.is_not_nil(opts.cron)
                    end,
                },
                {
                    args = "for=2h",
                    check = function(opts)
                        assert.is_not_nil(opts.expires_in_ms)
                    end,
                },
                {
                    args = "max=10",
                    check = function(opts)
                        assert.are.equal(10, opts.max_iterations)
                    end,
                },
                {
                    args = 'cron="0 9 * * 1-5" tz=UTC',
                    check = function(opts)
                        assert.are.equal("UTC", opts.tz)
                    end,
                },
                {
                    args = "until=done",
                    check = function(opts)
                        assert.are.equal("done", opts.until_marker)
                    end,
                },
                {
                    args = "context=fresh",
                    check = function(opts)
                        assert.are.equal("fresh", opts.context)
                    end,
                },
                {
                    args = "context=reuse",
                    check = function(opts)
                        assert.are.equal("reuse", opts.context)
                    end,
                },
                {
                    args = 'context="fresh"',
                    check = function(opts)
                        assert.are.equal("fresh", opts.context)
                    end,
                },
                {
                    args = "10m",
                    check = function(opts)
                        assert.are.equal(600000, opts.interval_ms)
                    end,
                },
            }
            for _, case in ipairs(cases) do
                local opts, err = Loop.parse_start_args(case.args)
                assert.is_nil(err, ("parse %s failed: %s"):format(case.args, tostring(err)))
                assert.is_not_nil(opts, case.args)
                case.check(opts)
            end
        end)

        it("rejects invalid or duplicate context= values", function()
            local opts, err = Loop.parse_start_args("context=bogus")
            assert.is_nil(opts)
            assert.is_not_nil(err)
            local dup_opts, dup_err = Loop.parse_start_args("context=fresh context=reuse")
            assert.is_nil(dup_opts)
            assert.is_not_nil(dup_err)
        end)
    end)

    describe("blink source", function()
        --- Run get_completions synchronously and return its response.
        ---@param line string
        ---@return table result
        local function blink_result(line)
            local result
            Blink.new():get_completions({ line = line, cursor = { 1, #line } }, function(res)
                result = res
            end)
            assert.is_not_nil(result, ("no blink result for %q"):format(line))
            return result
        end

        --- Build the explicit textEdit a loop item must carry.
        ---@param line string
        ---@param start_col integer
        ---@param new_text string
        ---@return lsp.TextEdit
        local function text_edit_for(line, start_col, new_text)
            return {
                newText = new_text,
                range = {
                    start = { line = 0, character = start_col },
                    ["end"] = { line = 0, character = #line },
                },
            }
        end

        it("returns loop argument items with fields, kinds and sort order for /loop ", function()
            local result = blink_result("/loop ")
            assert.is_true(result.is_incomplete_forward)
            assert.is_true(result.is_incomplete_backward)
            local items = result.items
            local candidates = LoopArgs.complete("/loop ").items
            assert.are.equal(24, #items)
            assert.are.equal(#candidates, #items)
            for idx, candidate in ipairs(candidates) do
                local item = items[idx]
                local is_value = candidate.kind == "value" or candidate.kind == "duration" or candidate.kind == "loop"
                assert.are.equal(candidate.label, item.label)
                assert.are.equal(is_value and Kinds.Value or Kinds.Keyword, item.kind)
                assert.are.equal(candidate.insert, item.insertText)
                assert.are.equal(candidate.label, item.filterText)
                assert.same(text_edit_for("/loop ", 6, candidate.insert), item.textEdit)
                assert.are.equal(string.format("0%03d", idx) .. candidate.label, item.sortText)
                assert.are.equal(0, item.score_offset)
                assert.same({ description = candidate.description }, item.labelDetails)
                assert.is_truthy(#item.labelDetails.description > 0)
            end
            assert.are.equal("cron=", items[1].label)
            assert.are.equal("0001cron=", items[1].sortText)
            assert.are.equal(Kinds.Keyword, items[1].kind)
            assert.are.equal("at=", items[2].label)
            assert.are.equal("0002at=", items[2].sortText)
            assert.are.equal("context=", items[8].label)
            assert.are.equal("0008context=", items[8].sortText)
            assert.are.equal(Kinds.Keyword, items[8].kind)
            assert.are.equal("1m", items[9].label)
            assert.are.equal("0009" .. "1m", items[9].sortText)
            assert.are.equal(Kinds.Value, items[9].kind)
            assert.are.equal("list", items[19].label)
            assert.are.equal("0019list", items[19].sortText)
            assert.are.equal(Kinds.Keyword, items[19].kind)
            assert.are.equal("stop", items[24].label)
            assert.are.equal("0024stop", items[24].sortText)
        end)

        it("handles tab whitespace after /loop as argument completion", function()
            local line = "/loop\tpa"
            local result = blink_result(line)
            assert.is_true(result.is_incomplete_forward)
            assert.is_true(result.is_incomplete_backward)
            assert.same({ "pace=", "pause" }, labels(result.items))
            local candidates = LoopArgs.complete(line).items
            for idx, item in ipairs(result.items) do
                assert.are.equal(candidates[idx].insert, item.insertText)
                assert.same(text_edit_for(line, 6, candidates[idx].insert), item.textEdit)
            end
        end)

        it("treats a tab as a boundary before @mention triggers", function()
            with_files({ "fi.lua" })
            with_providers({})
            local line = "/loop\t@fi"
            local result = blink_result(line)
            assert.is_true(result.is_incomplete_forward)
            assert.is_true(result.is_incomplete_backward)
            local found
            for _, item in ipairs(result.items) do
                if item.insertText == "@fi.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
            assert.are.equal(Kinds.File, found.kind)
            assert.are.equal(line:find("@", 1, true) - 1, found.textEdit.range.start.character)
            assert.are.equal(#line, found.textEdit.range["end"].character)
        end)

        it("completes context= values and closes quoted context values", function()
            local result = blink_result("/loop context=f")
            assert.are.equal(1, #result.items)
            local item = result.items[1]
            assert.are.equal("fresh", item.label)
            assert.are.equal("fresh", item.insertText)
            assert.are.equal("fresh", item.filterText)
            assert.are.equal(Kinds.Value, item.kind)
            local candidate = LoopArgs.complete("/loop context=f").items[1]
            assert.same(text_edit_for("/loop context=f", 14, "fresh"), item.textEdit)
            assert.same({ description = candidate.description }, item.labelDetails)

            local quoted = blink_result('/loop context="f')
            assert.are.equal(1, #quoted.items)
            assert.are.equal("fresh", quoted.items[1].label)
            assert.are.equal('fresh"', quoted.items[1].insertText)
            assert.same(text_edit_for('/loop context="f', 15, 'fresh"'), quoted.items[1].textEdit)
        end)

        it("filters /loop pa to pace=/pause and edits from the current token", function()
            local result = blink_result("/loop pa")
            assert.is_true(result.is_incomplete_forward)
            assert.is_true(result.is_incomplete_backward)
            assert.same({ "pace=", "pause" }, labels(result.items))
            for idx, item in ipairs(result.items) do
                local candidate = LoopArgs.complete("/loop pa").items[idx]
                assert.same(text_edit_for("/loop pa", 6, candidate.insert), item.textEdit)
                assert.are.equal(6, item.textEdit.range.start.character)
                assert.are.equal(8, item.textEdit.range["end"].character)
            end
        end)

        it("returns value items starting after = for /loop pace=", function()
            local result = blink_result("/loop pace=")
            local candidates = LoopArgs.complete("/loop pace=").items
            assert.are.equal(2, #result.items)
            assert.same({ "auto", "fixed" }, labels(result.items))
            for idx, item in ipairs(result.items) do
                assert.are.equal(candidates[idx].insert, item.insertText)
                assert.are.equal(Kinds.Value, item.kind)
                assert.are.equal(11, item.textEdit.range.start.character)
                assert.are.equal(#"/loop pace=", item.textEdit.range["end"].character)
                assert.same({ description = candidates[idx].description }, item.labelDetails)
            end
            assert.are.equal("auto", result.items[1].insertText)
            assert.are.equal("fixed", result.items[2].insertText)
        end)

        it("closes quotes and edits after the opening quote for /loop cron=", function()
            local line = '/loop cron="'
            local result = blink_result(line)
            local candidates = LoopArgs.complete(line).items
            assert.are.equal(#candidates, #result.items)
            for idx, item in ipairs(result.items) do
                assert.are.equal(12, item.textEdit.range.start.character)
                assert.are.equal(12, item.textEdit.range["end"].character)
                assert.are.equal(candidates[idx].insert, item.insertText)
                assert.are.equal('"', item.insertText:sub(-1))
                assert.same(text_edit_for(line, 12, candidates[idx].insert), item.textEdit)
            end
            assert.are.equal("*/5 * * * *", result.items[1].label)
            assert.are.equal('*/5 * * * *"', result.items[1].insertText)
        end)

        it("returns empty flags-true items for /loop until=@x instead of mentions", function()
            with_files({ "xfile.lua" })
            with_providers({})
            local result = blink_result("/loop until=@x")
            assert.same({}, result.items)
            assert.is_true(result.is_incomplete_forward)
            assert.is_true(result.is_incomplete_backward)
        end)

        it("falls back to @mention when until= opens a quote without grouping", function()
            with_files({ "fixture.lua" })
            with_providers({})
            local line = '/loop until="check @fi'
            local result = blink_result(line)
            local found
            for _, item in ipairs(result.items) do
                if item.insertText == "@fixture.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
            assert.are.equal(Kinds.File, found.kind)
        end)

        it("still completes @mentions after prompt text", function()
            with_files({ "fixture.lua", "src/other.lua" })
            with_providers({})
            local line = "/loop 10m fix @fi"
            local result = blink_result(line)
            local found
            for _, item in ipairs(result.items) do
                if item.insertText == "@fixture.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
            assert.are.equal(Kinds.File, found.kind)
            assert.are.equal("@fixture.lua", found.filterText)
            assert.are.equal(line:find("@", 1, true) - 1, found.textEdit.range.start.character)
            assert.are.equal(#line, found.textEdit.range["end"].character)
        end)

        it("keeps slash-command completion for /loop and /loo", function()
            with_commands({})
            local loop_result = blink_result("/loop")
            assert.are.equal(1, #loop_result.items)
            local loop_item = loop_result.items[1]
            assert.are.equal("/loop", loop_item.label)
            assert.are.equal(Kinds.Keyword, loop_item.kind)
            assert.are.equal("/loop", loop_item.insertText)
            assert.are.equal("/loop", loop_item.filterText)
            assert.same(text_edit_for("/loop", 0, "/loop"), loop_item.textEdit)
            assert.are.equal("0loop", loop_item.sortText)
            assert.are.equal(0, loop_item.score_offset)
            assert.are.equal(
                "Repeat a prompt on an interval, cron or self-paced schedule",
                loop_item.labelDetails.description
            )
            assert.is_true(loop_result.is_incomplete_forward)
            assert.is_true(loop_result.is_incomplete_backward)

            local l_result = blink_result("/loo")
            assert.are.equal(1, #l_result.items)
            local l_item = l_result.items[1]
            assert.are.equal("/loop", l_item.label)
            assert.are.equal(Kinds.Keyword, l_item.kind)
            assert.same(text_edit_for("/loo", 0, "/loop"), l_item.textEdit)
            assert.are.equal("0loop", l_item.sortText)
            assert.are.equal(
                "Repeat a prompt on an interval, cron or self-paced schedule",
                l_item.labelDetails.description
            )
        end)
    end)

    describe("omnifunc source", function()
        local buf = nil
        local orig_buf = nil
        local orig_virtualedit = nil
        local temp_bufs = {}

        --- Create a temp prompt buffer and make it current.
        ---@return integer bufnr
        local function new_temp_buf()
            local bufnr = vim.api.nvim_create_buf(false, true)
            temp_bufs[#temp_bufs + 1] = bufnr
            vim.api.nvim_set_current_buf(bufnr)
            vim.bo[bufnr].filetype = "pi-chat-prompt"
            return bufnr
        end

        before_each(function()
            temp_bufs = {}
            orig_buf = vim.api.nvim_get_current_buf()
            orig_virtualedit = vim.wo.virtualedit
            buf = new_temp_buf()
            vim.wo.virtualedit = "onemore"
        end)

        after_each(function()
            if orig_buf and vim.api.nvim_buf_is_valid(orig_buf) then
                pcall(vim.api.nvim_set_current_buf, orig_buf)
            end
            for _, temp_buf in ipairs(temp_bufs) do
                if vim.api.nvim_buf_is_valid(temp_buf) then
                    pcall(vim.api.nvim_buf_delete, temp_buf, { force = true })
                end
            end
            pcall(function()
                vim.wo.virtualedit = orig_virtualedit
            end)
        end)

        --- Put a single prompt line in the temp buffer with cursor at its end.
        ---@param line string
        local function set_prompt(line)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
            vim.api.nvim_win_set_cursor(0, { 1, #line })
            assert.are.equal(#line, vim.fn.col(".") - 1)
        end

        --- Run findstart + completefunc for a prompt line.
        ---@param line string
        ---@return integer start_col
        ---@return table[] items
        ---@return string base
        local function complete_line(line)
            set_prompt(line)
            local start_col = Omnifunc.completefunc(1, "")
            local base = line:sub(start_col + 1)
            local items = Omnifunc.completefunc(0, base)
            return start_col, items, base
        end

        it("maps /loop pa candidates while preserving order and kinds", function()
            local start_col, items = complete_line("/loop pa")
            assert.are.equal(6, start_col)
            local candidates = LoopArgs.complete("/loop pa").items
            assert.same({
                {
                    word = "pace=",
                    abbr = "pace=",
                    menu = "[Pi] loop",
                    info = candidates[1].description,
                    kind = "c",
                },
                {
                    word = "pause",
                    abbr = "pause",
                    menu = "[Pi] loop",
                    info = candidates[2].description,
                    kind = "c",
                },
            }, items)
        end)

        it("maps /loop pace= value items with v kind", function()
            local start_col, items = complete_line("/loop pace=")
            assert.are.equal(11, start_col)
            local candidates = LoopArgs.complete("/loop pace=").items
            assert.same({
                {
                    word = "auto",
                    abbr = "auto",
                    menu = "[Pi] loop",
                    info = candidates[1].description,
                    kind = "v",
                },
                {
                    word = "fixed",
                    abbr = "fixed",
                    menu = "[Pi] loop",
                    info = candidates[2].description,
                    kind = "v",
                },
            }, items)
        end)

        it("maps mixed option, duration and subcommand kinds for /loop ", function()
            local start_col, items = complete_line("/loop ")
            assert.are.equal(6, start_col)
            local candidates = LoopArgs.complete("/loop ").items
            assert.are.equal(24, #items)
            assert.are.equal(#candidates, #items)
            local kinds = {}
            for i, item in ipairs(items) do
                local candidate = candidates[i]
                local expected_kind
                if candidate.kind == "value" or candidate.kind == "duration" or candidate.kind == "loop" then
                    expected_kind = "v"
                else
                    assert.is_true(candidate.kind == "option" or candidate.kind == "subcommand")
                    expected_kind = "c"
                end
                assert.are.equal(candidate.insert, item.word)
                assert.are.equal(candidate.label, item.abbr)
                assert.are.equal("[Pi] loop", item.menu)
                assert.are.equal(candidate.description, item.info)
                assert.are.equal(expected_kind, item.kind)
                kinds[candidate.label] = item.kind
            end
            assert.are.equal("c", kinds["cron="])
            assert.are.equal("v", kinds["10m"])
            assert.are.equal("c", kinds["list"])
            assert.are.equal("c", kinds["context="])
        end)

        it("maps /loop context=f to a fresh item with v kind", function()
            local start_col, items = complete_line("/loop context=f")
            assert.are.equal(14, start_col)
            assert.are.equal(1, #items)
            local candidate = LoopArgs.complete("/loop context=f").items[1]
            assert.same({
                {
                    word = "fresh",
                    abbr = "fresh",
                    menu = "[Pi] loop",
                    info = candidate.description,
                    kind = "v",
                },
            }, items)
            assert.is_truthy(#items[1].info > 0)
            assert.is_truthy(items[1].info:find("clean", 1, true))
        end)

        it("handles tab whitespace after /loop as argument completion", function()
            local line = "/loop\tpa"
            local start_col, items = complete_line(line)
            assert.are.equal(6, start_col)
            local candidates = LoopArgs.complete(line).items
            assert.are.equal(2, #items)
            assert.are.equal(candidates[1].insert, items[1].word)
            assert.are.equal(candidates[2].insert, items[2].word)
            assert.are.equal("c", items[1].kind)
            assert.are.equal("c", items[2].kind)
        end)

        it("handles tab whitespace before @mention triggers", function()
            with_files({ "fi.lua" })
            with_providers({})
            local line = "/loop\t@fi"
            set_prompt(line)
            local start_col = Omnifunc.completefunc(1, "")
            assert.are.equal(line:find("@", 1, true) - 1, start_col)
            local base = line:sub(start_col + 1)
            assert.are.equal("@fi", base)
            local items = Omnifunc.completefunc(0, base)
            local found
            for _, item in ipairs(items) do
                if item.word == "@fi.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
            assert.are.equal("f", found.kind)
        end)

        it("does not reuse pending argument state when the line prefix changes", function()
            with_files({})
            with_providers({})
            set_prompt("/loop pa")
            assert.are.equal(6, Omnifunc.completefunc(1, ""))
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "/other pa" })
            local items = Omnifunc.completefunc(0, "pa")
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "/loop pa" })
            assert.same({}, items)
        end)

        it("returns parameter items when Neovim removes the base from the line", function()
            with_files({ "alpha.lua", "beta.lua" })
            with_providers({})
            set_prompt("/loop pa")
            assert.are.equal(6, Omnifunc.completefunc(1, ""))
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "/loop " })
            local items = Omnifunc.completefunc(0, "pa")
            local candidates = LoopArgs.complete("/loop pa").items
            assert.same({
                {
                    word = "pace=",
                    abbr = "pace=",
                    menu = "[Pi] loop",
                    info = candidates[1].description,
                    kind = "c",
                },
                {
                    word = "pause",
                    abbr = "pause",
                    menu = "[Pi] loop",
                    info = candidates[2].description,
                    kind = "c",
                },
            }, items)
        end)

        it("does not reuse pending argument state when base mismatches", function()
            with_files({ "fixture.lua" })
            with_providers({})
            set_prompt("/loop pa")
            assert.are.equal(6, Omnifunc.completefunc(1, ""))
            local items = Omnifunc.completefunc(0, "@fi")
            local found
            for _, item in ipairs(items) do
                assert.are_not.equal("pace=", item.word)
                if item.word == "@fixture.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
        end)

        it("does not reuse pending argument state from another buffer", function()
            with_files({ "alpha.lua" })
            with_providers({})
            set_prompt("/loop pa")
            assert.are.equal(6, Omnifunc.completefunc(1, ""))
            local other = new_temp_buf()
            vim.api.nvim_buf_set_lines(other, 0, -1, false, { "/loop pa" })
            local items = Omnifunc.completefunc(0, "pa")
            pcall(vim.api.nvim_set_current_buf, buf)
            local found
            for _, item in ipairs(items) do
                assert.are_not.equal("pace=", item.word)
                if item.word == "@alpha.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
        end)

        it("clears pending argument state on a non-slash findstart", function()
            with_files({ "fixture.lua" })
            with_providers({})
            set_prompt("/loop pa")
            assert.are.equal(6, Omnifunc.completefunc(1, ""))
            set_prompt("@fi")
            assert.are.equal(0, Omnifunc.completefunc(1, ""))
            local items = Omnifunc.completefunc(0, "@fi")
            local found
            for _, item in ipairs(items) do
                assert.are_not.equal("pace=", item.word)
                if item.word == "@fixture.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
        end)

        it("falls back to @mentions for until= with an unclosed quote", function()
            with_files({ "fixture.lua" })
            with_providers({})
            local line = '/loop until="check @fi'
            set_prompt(line)
            local start_col = Omnifunc.completefunc(1, "")
            assert.are.equal(line:find("@", 1, true) - 1, start_col)
            local base = line:sub(start_col + 1)
            assert.are.equal("@fi", base)
            local items = Omnifunc.completefunc(0, base)
            local found
            for _, item in ipairs(items) do
                if item.word == "@fixture.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
        end)

        it("returns no items for /loop until=@x and does not use mentions", function()
            with_files({ "xfile.lua" })
            with_providers({})
            local start_col, items = complete_line("/loop until=@x")
            assert.are.equal(12, start_col)
            assert.same({}, items)
        end)

        it("falls back to @mention completion after prompt text", function()
            with_files({ "fixture.lua" })
            with_providers({})
            local line = "/loop 10m fix @fi"
            set_prompt(line)
            local start_col = Omnifunc.completefunc(1, "")
            assert.are.equal(line:find("@", 1, true) - 1, start_col)
            local base = line:sub(start_col + 1)
            assert.are.equal("@fi", base)
            local items = Omnifunc.completefunc(0, base)
            local found
            for _, item in ipairs(items) do
                if item.word == "@fixture.lua" then
                    found = item
                end
            end
            assert.is_not_nil(found)
            assert.are.equal("f", found.kind)
            assert.are.equal("[Pi]", found.menu)
            assert.is_nil(found.info)
        end)

        it("keeps /loop command completion for /loo", function()
            with_commands({})
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "/loo" })
            vim.api.nvim_win_set_cursor(0, { 1, 3 })
            local start_col = Omnifunc.completefunc(1, "")
            assert.are.equal(0, start_col)
            local items = Omnifunc.completefunc(0, "/loo")
            assert.same({
                {
                    word = "/loop",
                    kind = "c",
                    menu = "[Pi]",
                    info = "local: Repeat a prompt on an interval, cron or self-paced schedule",
                },
            }, items)
        end)

        it("maps management loop ids to v kind", function()
            with_loops(sample_loops)
            local start_col, items = complete_line("/loop status ")
            assert.are.equal(13, start_col)
            assert.are.equal(2, #items)
            assert.are.equal("a1b2c3d4", items[1].word)
            assert.are.equal("a1b2c3d4", items[1].abbr)
            assert.are.equal("[Pi] loop", items[1].menu)
            assert.are.equal("waiting · every 10m · check build", items[1].info)
            assert.are.equal("v", items[1].kind)
            assert.are.equal("b2c3d4e5", items[2].word)
            assert.are.equal("v", items[2].kind)
        end)
    end)
end)
