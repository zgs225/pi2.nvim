--- Self-check for `tests/completion_scoring_contract_spec.lua`: every rank
--- constant must be OBSERVABLE through the public completion path, or the
--- contract has quietly gone blind (the failure mode that let
--- `scripts/verify_ranking.lua` stay green with `NAME_BONUS`, `BONUS_SEP`,
--- `BONUS_WORD`, `BONUS_CAMEL`, `GAP_START` and smart-case zeroed).
---
--- Each case mutates the REAL `lua/pi/completion/rank.lua` ON DISK — the path is
--- derived from this spec's own location, never spelled out (G34) — loads the
--- mutated text as a fresh chunk, installs it as `pi.completion.rank` and clears
--- `package.loaded["pi.completion"]` so `complete_files` re-resolves it, then
--- replays the contract scenarios and compares the ORDER they produce.
---
--- A mutation that changes no scenario fails the case that names it: that
--- constant would then be pinned by nothing at all. The identity control runs
--- the same machinery on the unmutated source and requires exactly zero changes,
--- so the harness itself can never be the thing that moves an order.
---
--- `SCORE_MATCH` is deliberately absent from the mutation list: every candidate
--- matches exactly #needle bytes, so that term shifts the whole window equally
--- and no ordering can observe it. The contract pins it through `ctx.score`, and
--- the invariant is asserted explicitly below.
describe("completion scoring mutants", function()
    --- The contract scenarios, duplicated on purpose: this spec must keep working
    --- (and keep failing loudly) when the contract spec is edited, so it never reads
    --- that file. The arithmetic behind each expectation lives in
    --- `tests/completion_scoring_contract_spec.lua`.
    ---@class pi.SpecScenario
    ---@field name string identifier, reported when a mutation is or is not caught
    ---@field query string typed text after "@"
    ---@field files string[] the corpus handed to the file cache

    ---@type pi.SpecScenario[]
    local SCENARIOS = {
        { name = "score_match", query = "abcd", files = { "z/abcd.txt" } },
        { name = "bonus_sep", query = "abcd", files = { "z/a.bcd.txt", "z/xabcd.txt" } },
        { name = "bonus_word", query = "abcd", files = { "z/a_bc_d.txt", "z/axbcd.txt" } },
        { name = "bonus_camel", query = "abcd", files = { "z/aB.cD.txt", "z/a_bcd.txt" } },
        { name = "bonus_dot", query = "abcd", files = { "z/a.b.c.d.txt", "z/a_bxcxd.txt" } },
        { name = "bonus_consecutive", query = "abcd", files = { "z/xabcd.txt", "z/axbxcxd.txt" } },
        { name = "first_char_mult", query = "abcd", files = { "z/abcd.txt", "z/xaBCD.txt" } },
        { name = "gap_start", query = "abcd", files = { "z/a_bxcxd.txt", "z/xaBCD.txt" } },
        { name = "gap_extension", query = "abcd", files = { "z/a......b.....cd.txt", "z/a.b.c.d.txt" } },
        { name = "name_bonus", query = "abcd", files = { "z/xaBCD.txt", "x/abc/d.txt" } },
        { name = "name_exact", query = "abcd", files = { "z/abcd", "z/aBcd.txt" } },
        { name = "smart_case_insensitive", query = "init", files = { "z/INIT.md", "z/init.lua" } },
        { name = "smart_case_sensitive", query = "INIT", files = { "z/INIT.md", "z/init.lua" } },
    }

    --- The scenario names, for the failure message of an uncaught mutant.
    local SCENARIO_NAMES = {}
    for i, scenario in ipairs(SCENARIOS) do
        SCENARIO_NAMES[i] = scenario.name
    end

    ---@class pi.SpecMutation
    ---@field name string the constant (or knob) the mutation disables, used in messages
    ---@field pattern string Lua pattern that finds it in `rank.lua`
    ---@field replacement string what it becomes (0 disables a bonus/penalty)

    --- One constant per mutation. Every replacement is a real edit of the
    --- constants table, so a refactor that renames or reshapes one makes the
    --- substitution miss and the case fail instead of silently no-opping.
    ---@type pi.SpecMutation[]
    local MUTATIONS = {
        { name = "NAME_BONUS", pattern = "M%.NAME_BONUS%s*=%s*%d+", replacement = "M.NAME_BONUS = 0" },
        { name = "BONUS_SEP", pattern = "M%.BONUS_SEP%s*=%s*%d+", replacement = "M.BONUS_SEP = 0" },
        { name = "BONUS_WORD", pattern = "M%.BONUS_WORD%s*=%s*%d+", replacement = "M.BONUS_WORD = 0" },
        { name = "BONUS_CAMEL", pattern = "M%.BONUS_CAMEL%s*=%s*%d+", replacement = "M.BONUS_CAMEL = 0" },
        { name = "BONUS_DOT", pattern = "M%.BONUS_DOT%s*=%s*%d+", replacement = "M.BONUS_DOT = 0" },
        {
            name = "BONUS_CONSECUTIVE",
            pattern = "M%.BONUS_CONSECUTIVE%s*=%s*%d+",
            replacement = "M.BONUS_CONSECUTIVE = 0",
        },
        { name = "FIRST_CHAR_MULT", pattern = "M%.FIRST_CHAR_MULT%s*=%s*%d+", replacement = "M.FIRST_CHAR_MULT = 0" },
        { name = "GAP_START", pattern = "M%.GAP_START%s*=%s*%d+", replacement = "M.GAP_START = 0" },
        { name = "GAP_EXTENSION", pattern = "M%.GAP_EXTENSION%s*=%s*%d+", replacement = "M.GAP_EXTENSION = 0" },
        { name = "NAME_EXACT", pattern = "M%.NAME_EXACT%s*=%s*%d+", replacement = "M.NAME_EXACT = 0" },
        {
            name = "smart-case",
            pattern = "local%s+sensitive%s*=%s*query%s*~=%s*query:lower%(%)",
            replacement = "local sensitive = false",
        },
    }

    --- Absolute path of the checkout root: this spec lives in `<root>/tests/`.
    ---@return string
    local function plugin_root()
        local source = debug.getinfo(1, "S").source:gsub("^@", "")
        return vim.fn.fnamemodify(source, ":p:h:h")
    end

    local RANK_PATH = plugin_root() .. "/lua/pi/completion/rank.lua"

    --- Read a file as raw bytes.
    ---@param path string
    ---@return string
    local function read_file(path)
        local handle = io.open(path, "rb")
        assert.is_not_nil(handle, "cannot read " .. path)
        local text = handle:read("*a")
        handle:close()
        return text
    end

    local SOURCE = read_file(RANK_PATH)

    --- Corpus handed to `complete_files` for the scenario under test.
    ---@type string[]
    local current_files = {}

    --- `pi.cache.files` stub: the ranking must read this fixed corpus, never the
    --- developer's checkout (G17/G18 — no spec touches the real pi data dir).
    ---@type table
    local files_stub = {
        ---@param _cwd string? workspace cwd; one corpus per scenario, so ignored
        ---@return string[]
        list = function(_cwd)
            return current_files
        end,
        ---@return boolean
        exists = function()
            return false
        end,
        ---@return boolean
        is_pi_prompt_buf = function()
            return false
        end,
    }

    --- `pi.sessions.manager` stub: no tab has a session, so no workspace cwd is
    --- resolved and the corpus above is what the ranking sees.
    ---@type table
    local manager_stub = {
        ---@return nil
        get = function()
            return nil
        end,
    }

    ---@type table?
    local saved_rank
    ---@type table?
    local saved_completion
    ---@type table?
    local saved_files
    ---@type table?
    local saved_manager

    before_each(function()
        saved_rank = package.loaded["pi.completion.rank"]
        saved_completion = package.loaded["pi.completion"]
        saved_files = package.loaded["pi.cache.files"]
        saved_manager = package.loaded["pi.sessions.manager"]

        package.loaded["pi.cache.files"] = files_stub
        package.loaded["pi.sessions.manager"] = manager_stub
        -- Start every case from the module the way a fresh editor would see it.
        package.loaded["pi.completion.rank"] = nil
        package.loaded["pi.completion"] = nil
    end)

    after_each(function()
        package.loaded["pi.completion.rank"] = saved_rank
        package.loaded["pi.completion"] = saved_completion
        package.loaded["pi.cache.files"] = saved_files
        package.loaded["pi.sessions.manager"] = saved_manager
    end)

    --- Compile `source` into a fresh chunk and make it the live ranking module.
    --- `pi.completion` is dropped too, because it captures `Rank` at load time.
    ---@param source string
    local function install(source)
        local chunk, load_error = load(source, "@" .. RANK_PATH)
        assert.True(type(chunk) == "function", "rank.lua did not compile: " .. tostring(load_error))
        package.loaded["pi.completion.rank"] = chunk()
        package.loaded["pi.completion"] = nil
    end

    --- Apply one mutation as a text substitution.
    ---@param source string
    ---@param mutation pi.SpecMutation
    ---@return string mutated
    local function mutate(source, mutation)
        local mutated, replaced = source:gsub(mutation.pattern, mutation.replacement, 1)
        assert.True(
            replaced == 1,
            string.format(
                "the `%s` mutation matched no source in %s (%d substitutions) — the constant was renamed or "
                    .. "reshaped, so this mutation would silently test nothing",
                mutation.name,
                RANK_PATH,
                replaced
            )
        )
        assert.True(mutated ~= source, "the `" .. mutation.name .. "` mutation left the source unchanged")
        return mutated
    end

    --- The ordered fuzzy paths of one scenario, joined into a comparable value.
    --- Only the ORDER is recorded: a constant that merely shifts every score by
    --- the same amount is not user-visible here (see the SCORE_MATCH case).
    ---@param scenario pi.SpecScenario
    ---@return string
    local function outcome(scenario)
        current_files = scenario.files
        local out = {}
        require("pi.completion").complete_files(scenario.query, function(path, _kind, is_fuzzy)
            if is_fuzzy then
                out[#out + 1] = path
            end
            return { path = path }
        end)
        return table.concat(out, " ")
    end

    --- Every scenario's outcome under the module currently installed.
    ---@return table<string, string>
    local function outcomes()
        local out = {}
        for _, scenario in ipairs(SCENARIOS) do
            out[scenario.name] = outcome(scenario)
        end
        return out
    end

    --- Names of the scenarios whose outcome differs between two runs.
    ---@param before table<string, string>
    ---@param after table<string, string>
    ---@return string[]
    local function changed(before, after)
        local out = {}
        for _, scenario in ipairs(SCENARIOS) do
            if before[scenario.name] ~= after[scenario.name] then
                out[#out + 1] = scenario.name
            end
        end
        return out
    end

    it("identity control: reloading the unmutated source moves no scenario", function()
        local before = outcomes()
        install(SOURCE)
        local after = outcomes()
        assert.same({}, changed(before, after))
        -- The load path itself is not vacuous: the scenarios still rank something.
        for _, scenario in ipairs(SCENARIOS) do
            assert.True(after[scenario.name] ~= "", "scenario `" .. scenario.name .. "` ranked nothing")
        end
    end)

    it("SCORE_MATCH shifts every score equally, so no order can observe it", function()
        -- Every candidate matches exactly #needle bytes (that is what a
        -- subsequence match IS), so the per-byte term is a constant offset for
        -- the whole window. Asserted rather than assumed: the field is pinned by
        -- `ctx.score` in the contract spec, not by an ordering here.
        local before = outcomes()
        local mutated, replaced = SOURCE:gsub("M%.SCORE_MATCH%s*=%s*%d+", "M.SCORE_MATCH = 0", 1)
        assert.True(replaced == 1, "the SCORE_MATCH mutation matched no source in " .. RANK_PATH)
        install(mutated)
        assert.same({}, changed(before, outcomes()))
    end)

    for _, mutation in ipairs(MUTATIONS) do
        it("is observable: " .. mutation.name, function()
            local before = outcomes()
            install(mutate(SOURCE, mutation))
            local moved = changed(before, outcomes())
            assert.True(
                #moved > 0,
                string.format(
                    "`%s` changed no scenario — the ranking contract no longer pins it (%d scenarios tried: %s)",
                    mutation.name,
                    #SCENARIOS,
                    table.concat(SCENARIO_NAMES, ", ")
                )
            )
        end)
    end
end)
