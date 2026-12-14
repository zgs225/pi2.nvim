--- Ordering contract for the @-mention rank constants (`pi.completion.rank`).
---
--- `scripts/verify_ranking.lua` pins the order the REAL corpus produces, but it
--- cannot see the constants: zeroing `NAME_BONUS`, `BONUS_SEP`, `BONUS_WORD`,
--- `BONUS_CAMEL`, `BONUS_DOT`, `BONUS_CONSECUTIVE`, `FIRST_CHAR_MULT`,
--- `GAP_START`, `GAP_EXTENSION` or `NAME_EXACT`, or disabling smart-case, left
--- every one of its 66 checks green — that corpus' top lists happen to survive.
--- The one-`it`-per-constant below is the unit-level counterpart: a 1-2 file
--- corpus per constant, picked so that flipping exactly that one constant
--- reverses the order the menu shows. `tests/completion_mutants_spec.lua` proves
--- the sensitivity mechanically (it re-runs these scenarios against a mutated
--- `rank.lua` and fails when a constant changes nothing).
---
--- Every expectation is read back through the PUBLIC path
--- (`require("pi.completion").complete_files`), so what is pinned is the popup
--- order, not an internal number. The arithmetic in each comment is
--- hand-computed from the constants:
---
---   * `SCORE_MATCH` 16 for every matched byte;
---   * the FIRST matched byte's boundary bonus is doubled (`FIRST_CHAR_MULT` 2):
---     `BONUS_SEP` 8 after "/" or at the path start, `BONUS_WORD` 6 after
---     "-"/"_"/" ", `BONUS_DOT` 4 after ".", `BONUS_CAMEL` 5 for a
---     lowercase->uppercase step;
---   * every later matched byte adds `SCORE_MATCH` plus its own boundary bonus,
---     then `BONUS_CONSECUTIVE` 4 when it is directly adjacent to the previous
---     match, or minus `GAP_START` 3 + (skipped bytes - 1) * `GAP_EXTENSION` 1
---     otherwise (a separator between two matches IS a skipped byte);
---   * a basename-only hit (tier A) adds `NAME_BONUS` 24, replaced by
---     `NAME_EXACT` 72 when the basename IS the needle. A whole-path-only hit
---     (tier B) gets no name bonus at all — that is what the same basename is
---     worth either way.
---
--- Score ties fall to the shorter path, then to the lexicographically smaller.
describe("completion scoring contract", function()
    --- Corpus handed to `complete_files` for the scenario under test.
    ---@type string[]
    local current_files = {}

    --- `pi.cache.files` stub: the ranking must read this fixed corpus, never the
    --- developer's checkout.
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

    --- `pi.sessions.manager` stub: no tab has a session, so the cache is read for
    --- Neovim's cwd and the corpus above is what comes back.
    ---@type table
    local manager_stub = {
        ---@return nil
        get = function()
            return nil
        end,
    }

    ---@type table?
    local saved_files
    ---@type table?
    local saved_manager

    before_each(function()
        saved_files = package.loaded["pi.cache.files"]
        saved_manager = package.loaded["pi.sessions.manager"]
        package.loaded["pi.cache.files"] = files_stub
        package.loaded["pi.sessions.manager"] = manager_stub
    end)

    after_each(function()
        package.loaded["pi.cache.files"] = saved_files
        package.loaded["pi.sessions.manager"] = saved_manager
    end)

    ---@class pi.SpecRankedItem
    ---@field path string candidate path as the menu receives it
    ---@field score integer? the rank score handed over in `ctx.score`

    --- Ranked (fuzzy) items `complete_files` emits for `query` over `files`, in
    --- menu order. Prefix matches are dropped: these corpora are built so that
    --- pass 1 is empty and the whole order comes from the ranked window.
    ---@param files string[]
    ---@param query string typed text after "@"
    ---@return pi.SpecRankedItem[]
    local function ranked(files, query)
        current_files = files
        ---@type pi.SpecRankedItem[]
        local out = {}
        require("pi.completion").complete_files(query, function(path, _kind, is_fuzzy, ctx)
            if is_fuzzy then
                out[#out + 1] = { path = path, score = ctx.score }
            end
            return { path = path }
        end)
        return out
    end

    --- The ranked paths of one run, in menu order.
    ---@param files string[]
    ---@param query string
    ---@return string[]
    local function paths(files, query)
        local items = ranked(files, query)
        local out = {}
        for i, item in ipairs(items) do
            out[i] = item.path
        end
        return out
    end

    --- The `ctx.score` values of one run, in menu order.
    ---@param files string[]
    ---@param query string
    ---@return (integer|nil)[]
    local function scores(files, query)
        local items = ranked(files, query)
        local out = {}
        for i, item in ipairs(items) do
            out[i] = item.score
        end
        return out
    end

    it("SCORE_MATCH: the per-byte term the menu is handed, though never its order", function()
        -- z/abcd.txt scores its basename ("abcd.txt"):
        --   16 ("a") + 8*2 (it starts right after the "/" of "z/", doubled) = 32
        --   + (16 + 4) * 3 ("b", "c", "d" adjacent)                       = 92
        --   + NAME_BONUS 24 (the basename is "abcd.txt", not "abcd")      = 116.
        -- The ORDER cannot see this constant: every candidate matches exactly
        -- #needle bytes, so the term shifts the whole window by the same amount.
        -- That is why the contract pins the value handed over in `ctx.score`, and
        -- why this constant is absent from the mutant list next door.
        assert.same({ 116 }, scores({ "z/abcd.txt" }, "abcd"))
    end)

    it("BONUS_SEP: a path-anchored hit outranks a mid-word one", function()
        -- z/a.bcd.txt: 32 ("a" right after "/"), then "b" one byte past the
        --   match behind a "." -> 16 + 4 - 3 = 17, "c"/"d" adjacent -> 20 each,
        --   + NAME_BONUS 24                                                 = 113.
        -- z/xabcd.txt: "a" after "x" earns no boundary bonus -> 16, then
        --   "b"/"c"/"d" adjacent -> 60, + 24                                = 100.
        -- 113 > 100, and 97 < 100 once BONUS_SEP is 0 (the start bonus is gone).
        assert.same({ "z/a.bcd.txt", "z/xabcd.txt" }, paths({ "z/a.bcd.txt", "z/xabcd.txt" }, "abcd"))
    end)

    it("BONUS_WORD: a '_' boundary outranks a mid-word hit", function()
        -- z/a_bc_d.txt: 32, "b" behind a "_" one byte past -> 16 + 6 - 3 = 19,
        --   "c" adjacent -> 20, "d" behind a "_" -> 19, + 24                  = 114.
        -- z/axbcd.txt: 32, "b" one byte past "a" with no boundary -> 13,
        --   "c"/"d" adjacent -> 20 each, + 24                                 = 109.
        -- 114 > 109, and 102 < 109 once BONUS_WORD is 0 (each "_" hit loses 6).
        assert.same({ "z/a_bc_d.txt", "z/axbcd.txt" }, paths({ "z/a_bc_d.txt", "z/axbcd.txt" }, "abcd"))
    end)

    it("BONUS_CAMEL: a camel step outranks a '_' step", function()
        -- z/aB.cD.txt: 32, "B" after a lowercase byte and adjacent -> 16 + 5 + 4
        --   = 25, "c" one byte past behind a "." -> 17, "D" adjacent after a
        --   lowercase byte -> 25, + 24                                        = 123.
        -- z/a_bcd.txt: 32, "b" behind a "_" one byte past -> 19, "c"/"d"
        --   adjacent -> 20 each, + 24                                         = 115.
        -- 123 > 115, and 113 < 115 once BONUS_CAMEL is 0 (two camel steps = 10).
        assert.same({ "z/aB.cD.txt", "z/a_bcd.txt" }, paths({ "z/aB.cD.txt", "z/a_bcd.txt" }, "abcd"))
    end)

    it("BONUS_DOT: a '.' boundary outranks the same gap without one", function()
        -- z/a.b.c.d.txt: 32, then "b"/"c"/"d" each one byte past the previous
        --   match behind a "." -> 16 + 4 - 3 = 17 each, + 24                  = 107.
        -- z/a_bxcxd.txt: 32, "b" behind a "_" one byte past -> 19, "c" after an
        --   "x" one byte past -> 13, "d" -> 13, + 24                          = 101.
        -- 107 > 101, and 95 < 101 once BONUS_DOT is 0 (three dots = 12).
        assert.same({ "z/a.b.c.d.txt", "z/a_bxcxd.txt" }, paths({ "z/a.b.c.d.txt", "z/a_bxcxd.txt" }, "abcd"))
    end)

    it("BONUS_CONSECUTIVE: an adjacent run outranks single-byte gaps", function()
        -- z/xabcd.txt: 16 ("a" after "x", no boundary bonus), "b"/"c"/"d"
        --   directly adjacent -> (16 + 4) * 3 = 60, + 24                      = 100.
        -- z/axbxcxd.txt: 32, then three single-byte gaps -> 16 - 3 = 13 each,
        --   + 24                                                              = 95.
        -- 100 > 95, and 88 < 95 once BONUS_CONSECUTIVE is 0 (three hits that
        -- were adjacent lose their 4 each).
        assert.same({ "z/xabcd.txt", "z/axbxcxd.txt" }, paths({ "z/xabcd.txt", "z/axbxcxd.txt" }, "abcd"))
    end)

    it("FIRST_CHAR_MULT: doubling the start bonus outranks two camel steps", function()
        -- z/abcd.txt: 16 + 8*2 = 32 ("a" right after "/"), "b"/"c"/"d" adjacent
        --   -> 60, + 24                                                       = 116.
        -- z/xaBCD.txt: 16 ("a" after "x"), then "B"/"C"/"D" adjacent, each
        --   camel step -> 25 + 20 + 20 = 81, + 24                             = 105.
        -- 116 > 105, and 100 < 105 once FIRST_CHAR_MULT is 0: the doubled 16 is
        -- all that keeps z/abcd.txt first.
        assert.same({ "z/abcd.txt", "z/xaBCD.txt" }, paths({ "z/abcd.txt", "z/xaBCD.txt" }, "abcd"))
    end)

    it("GAP_START: a scatter is charged per gap it opens", function()
        -- z/xaBCD.txt: 16, "B" camels -> 25, "C"/"D" adjacent -> 20 each,
        --   + 24                                                              = 105.
        -- z/a_bxcxd.txt: 32, three single-byte gaps -> 19 (word), 13, 13,
        --   + 24                                                              = 101.
        -- 105 > 101, and 110 > 105 once GAP_START is 0 (three gaps lose 3 each).
        assert.same({ "z/xaBCD.txt", "z/a_bxcxd.txt" }, paths({ "z/a_bxcxd.txt", "z/xaBCD.txt" }, "abcd"))
    end)

    it("GAP_EXTENSION: each extra skipped byte costs one more point", function()
        -- z/a.b.c.d.txt: 32, three one-byte gaps -> 17 each, + 24            = 107.
        -- z/a......b.....cd.txt: 32, then "b" after 6 skipped bytes behind a "."
        --   -> 16 + 4 - (3 + 5*1) = 12, "c" after 5 skipped bytes -> 16 + 4 -
        --   (3 + 4*1) = 13, "d" adjacent -> 20, + 24                          = 101.
        -- 107 > 101, and 110 > 107 once GAP_EXTENSION is 0: the 5 + 4 extra
        -- skipped bytes are the whole difference.
        assert.same(
            { "z/a.b.c.d.txt", "z/a......b.....cd.txt" },
            paths({ "z/a......b.....cd.txt", "z/a.b.c.d.txt" }, "abcd")
        )
    end)

    it("NAME_BONUS: a basename hit outranks an equal whole-path hit", function()
        -- z/xaBCD.txt is a tier-A (basename) hit: 16 + 25 ("B" camels) + 20 + 20
        --   = 81, + NAME_BONUS 24                                             = 105.
        -- x/abc/d.txt can only match as a whole path ("d.txt" has no "abcd"):
        --   32 ("a" right after "x/"), "b"/"c" adjacent -> 20 each, "d" behind
        --   a "/" one byte past -> 16 + 8 - 3 = 21 = 93, and NO name bonus.
        -- 105 > 93, and 81 < 93 once NAME_BONUS is 0.
        assert.same({ "z/xaBCD.txt", "x/abc/d.txt" }, paths({ "z/xaBCD.txt", "x/abc/d.txt" }, "abcd"))
    end)

    it("NAME_EXACT: a basename that IS the needle leads the window", function()
        -- z/abcd: the basename equals the needle -> 92 (as in SCORE_MATCH)
        --   + NAME_EXACT 72                                                   = 164.
        -- z/aBcd.txt: 16 + 25 ("B" camels) + 20 + 20 = 97, + NAME_BONUS 24
        --                                                                     = 121.
        -- 164 > 121, and 92 < 121 once NAME_EXACT is 0 — `0` is truthy in Lua,
        -- so that mutant lands on 0, not on NAME_BONUS.
        assert.same({ "z/abcd", "z/aBcd.txt" }, paths({ "z/abcd", "z/aBcd.txt" }, "abcd"))
    end)

    it("smart-case: an all-lowercase query matches every case", function()
        -- "init" has no uppercase byte, so matching is case-insensitive: both
        -- basenames score 92 (as in SCORE_MATCH) + 24 = 116, and the tie falls
        -- to the shorter path — z/INIT.md (9 bytes) before z/init.lua (10).
        assert.same({ "z/INIT.md", "z/init.lua" }, paths({ "z/INIT.md", "z/init.lua" }, "init"))
    end)

    it("smart-case: an uppercase query does not match a lowercase file", function()
        -- "INIT" carries an uppercase byte, so the needle is matched
        -- case-sensitively: "z/init.lua" has no "I" anywhere (neither its
        -- basename nor its path matches) and never reaches the window, while
        -- "z/INIT.md" scores 116 again.
        assert.same({ "z/INIT.md" }, paths({ "z/INIT.md", "z/init.lua" }, "INIT"))
    end)
end)
