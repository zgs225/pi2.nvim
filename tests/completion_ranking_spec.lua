--- Integration tests for the ranked @-mention file completion
--- (pi.completion.complete_files): basename tier, best-N window, smart-case,
--- directory candidates and the unchanged prefix (pass 1) output.
---
--- The strongest check here is the brute-force oracle: it scores every candidate
--- independently of the top-k window and compares the FULL output item by item.
describe("completion ranking", function()
    local Matcher = require("pi.completion")
    local Rank = require("pi.completion.rank")
    local FilesCache = require("pi.cache.files")

    local orig_list = FilesCache.list

    --- Install a fixed project file list for complete_files.
    ---@param files string[]
    local function with_files(files)
        FilesCache.list = function()
            return files
        end
    end

    --- Run complete_files and collect { path, kind, is_fuzzy, ctx }.
    ---@param prefix string
    ---@return table[]
    local function run(prefix)
        local out = {}
        Matcher.complete_files(prefix, function(path, kind, is_fuzzy, ctx)
            out[#out + 1] = { path, kind, is_fuzzy, ctx }
            return { path = path }
        end)
        return out
    end

    --- Fuzzy paths of a run, in result order.
    ---@param prefix string
    ---@return string[]
    local function fuzzy_paths(prefix)
        local out = {}
        for _, item in ipairs(run(prefix)) do
            if item[3] then
                out[#out + 1] = item[1]
            end
        end
        return out
    end

    ---@param list string[]
    ---@param value string
    ---@return boolean
    local function contains(list, value)
        for _, item in ipairs(list) do
            if item == value then
                return true
            end
        end
        return false
    end

    --- Assert that no path appears twice in a run.
    ---@param got table[]
    local function assert_no_duplicates(got)
        local seen = {}
        for _, item in ipairs(got) do
            assert.is_nil(seen[item[1]], "duplicate path " .. item[1])
            seen[item[1]] = true
        end
    end

    after_each(function()
        FilesCache.list = orig_list
        -- Config is read at call time (G20); do not leak a flipped knob.
        require("pi.config").setup({})
    end)

    describe("brute-force oracle", function()
        --- Deterministic LCG — the fixture must be byte-identical on every run.
        --- The high bits are used (`floor(state / 65536)`): the low bits of a
        --- classic LCG cycle far too fast to spread twelve segments.
        ---@param seed integer
        ---@return fun(): integer
        local function lcg(seed)
            local state = seed
            return function()
                state = (state * 1103515245 + 12345) % 2147483648
                return math.floor(state / 65536)
            end
        end

        local SEGMENTS = { "lua", "pi", "ui", "chat", "core", "edit", "ask", "todo", "tests", "docs", "src", "cfg" }
        local NAMES = { "init.lua", "main.lua", "core.lua", "chat.lua", "todo.md", "util_spec.lua", "notes.txt" }

        --- 30 generated-but-deterministic paths, every one at least one level deep.
        ---@return string[]
        local function generated_files()
            local next_int = lcg(2024)
            local out = {}
            local seen = {}
            while #out < 30 do
                local depth = next_int() % 3 + 1
                local parts = {}
                for d = 1, depth do
                    parts[d] = SEGMENTS[next_int() % #SEGMENTS + 1]
                end
                local path = table.concat(parts, "/") .. "/" .. NAMES[next_int() % #NAMES + 1]
                if not seen[path] then
                    seen[path] = true
                    out[#out + 1] = path
                end
            end
            return out
        end

        --- The basename of `path` and its 0-based byte offset, computed here so
        --- the reference does not lean on rank.memo.
        ---@param path string
        ---@return string name
        ---@return integer offset
        local function basename_of(path)
            local trimmed = path
            if trimmed:sub(-1) == "/" then
                trimmed = trimmed:sub(1, -2)
            end
            local name = trimmed:match("[^/]*$") or trimmed
            return name, #trimmed - #name
        end

        --- Directory prefixes of `files`, derived here, not by rank.memo.
        ---@param files string[]
        ---@return string[]
        local function dirs_of(files)
            local out = {}
            local seen = {}
            for _, path in ipairs(files) do
                local from = 1
                while true do
                    local slash = path:find("/", from, true)
                    if not slash then
                        break
                    end
                    local dir = path:sub(1, slash)
                    if not seen[dir] then
                        seen[dir] = true
                        out[#out + 1] = dir
                    end
                    from = slash + 1
                end
            end
            return out
        end

        --- Brute-force ranking: score EVERY candidate, sort with a comparator
        --- copied here (not imported), keep the first 100.
        ---
        --- `guard` counts candidates whose whole-path score beats their
        --- basename score: the basename tier keeps the FIRST score it found, so
        --- the queries below are chosen on a fixture where the two never
        --- disagree (asserted, so a fixture edit cannot silently weaken this).
        ---@param files string[]
        ---@param query string
        ---@return pi.CompletionRankEntry[] entries
        ---@return integer guard
        local function oracle(files, query)
            local sensitive, needle = Rank.needle(query)
            local candidates = {}
            local seen = {}
            local guard = 0

            ---@param path string
            local function consider(path)
                if seen[path] then
                    return
                end
                seen[path] = true
                local name, offset = basename_of(path)
                local name_target = sensitive and name or name:lower()
                local path_target = sensitive and path or path:lower()

                local best = nil
                local name_score = Rank.score(name_target, path, offset, needle)
                if name_score then
                    best = name_score + (name_target == needle and Rank.NAME_EXACT or Rank.NAME_BONUS)
                end
                local path_score = Rank.score(path_target, path, 0, needle)
                if name_score and path_score and path_score > best then
                    guard = guard + 1
                end
                if path_score and (not best or path_score > best) then
                    best = path_score
                end
                if best then
                    candidates[#candidates + 1] = { path = path, score = best }
                end
            end

            for _, file in ipairs(files) do
                consider(file)
            end
            for _, dir in ipairs(dirs_of(files)) do
                consider(dir)
            end

            table.sort(candidates, function(a, b)
                if a.score ~= b.score then
                    return a.score > b.score
                end
                if #a.path ~= #b.path then
                    return #a.path < #b.path
                end
                return a.path < b.path
            end)

            local out = {}
            for i = 1, math.min(#candidates, 100) do
                out[i] = candidates[i]
            end
            return out, guard
        end

        it("matches a full brute-force ranking item for item (S2-0)", function()
            local files = generated_files()
            with_files(files)

            for _, query in ipairs({ "edt", "dsc", "in" }) do
                local got = run(query)
                -- No generated path starts with the query: pass 1 is empty, so
                -- nothing is prefix-matched and no directory is blocked.
                for _, item in ipairs(got) do
                    assert.True(item[3], "unexpected prefix match for " .. query .. ": " .. item[1])
                end

                local expected, guard = oracle(files, query)
                assert.same(0, guard)
                assert.True(#expected > 5, "the oracle found too little for " .. query)
                assert.same(#expected, #got)
                for i, entry in ipairs(expected) do
                    assert.same(entry.path, got[i][1])
                    assert.same(entry.score, got[i][4].score)
                    assert.same(entry.path:sub(-1) == "/" and "dir" or "file", got[i][2])
                end
                assert_no_duplicates(got)
            end
        end)
    end)

    describe("ranking behavior", function()
        it("ranks a basename hit above scattered noise (S2-1 #1)", function()
            with_files({
                "tests/completion_init_spec.lua",
                "tests/ui_init_helpers_with_long_name.lua",
                "lua/pi/init.lua",
            })
            assert.same("lua/pi/init.lua", run("init")[1][1])
        end)

        it("ranks a consecutive run above a scattered one (S2-1 #2)", function()
            with_files({ "b/i_n_i_t_scattered_with_long_name.lua", "a/init.txt" })
            local got = fuzzy_paths("init")
            assert.same({ "a/init.txt", "b/i_n_i_t_scattered_with_long_name.lua" }, got)
        end)

        it("prefers a segment start under a slash query (S2-1 #3)", function()
            with_files({
                "lua/pi/ui/chat/layout/prompt.lua",
                "lua/pi/ui/chat/history.lua",
                "lua/pi/ui/chat/init.lua",
                "src/ui/chat/deep/notes.md",
                "src/cluix/y/z/chat.md", -- "ui/chat" only scatters across the slashes here
            })
            local got = fuzzy_paths("ui/chat")
            -- Scores are now the better of the two alignments, so the tail of a
            -- path decides how much of the run is reachable backwards:
            --   notes.md   160 = 16 + 8*2 ("u" after "/") + 20 (i) + 20 (/)
            --               + (16+8+4) ("c" after "/") + 20*3 (h, a, t) — one
            --               contiguous, boundary-anchored run, so the forward
            --               scan's fast path keeps it.
            --   init.lua   149 — backwards, anchored on the "t" of "init",
            --               5 bytes past "chat"'s "a": 16 + (16-7) + 20 +
            --               (16+8+4) + 20 + 20 + (16+8+4) + 8 (doubled start) =
            --               149. history.lua is the same arithmetic (its own "t"
            --               sits the same 5 bytes past), so they TIE at 149 and
            --               the tie falls to the shorter path (23 vs 26 bytes).
            --   prompt.lua 134 — same run, but its last "t" is the one in
            --               "prompt", 10 bytes past "a": 16 + (16-12) +
            --               (16-6) + (16+8+4) + 20 + 20 + (16+8+4) + 8 = 134.
            --   chat.md    133 — backwards too, but "ui" only scatters here:
            --               16 + 20 + 20 + (16+8+4) + 20 + (16-7) + 20 = 133.
            -- Forward-only these were 160/127/126/126/126, i.e. chat.md came
            -- SECOND; the backwards pass gives the `lua/pi/ui/chat/` hits +23 and
            -- chat.md only +6, which is what reverses them.
            assert.same({
                "src/ui/chat/deep/notes.md",
                "lua/pi/ui/chat/init.lua",
                "lua/pi/ui/chat/history.lua",
                "lua/pi/ui/chat/layout/prompt.lua",
                "src/cluix/y/z/chat.md",
            }, got)
        end)

        it("rewards a camel-case boundary (S2-1 #4)", function()
            with_files({ "lua/pi/ui/picnic.lua", "lua/pi/ui/PiConfig.lua" })
            assert.same("lua/pi/ui/PiConfig.lua", run("pc")[1][1])
        end)

        it("breaks a tie on the shorter path, then lexicographically (S2-1 #5)", function()
            with_files({ "deep/nested/dir/aa/util.lua", "aa/util.lua" })
            assert.same({ "aa/util.lua", "deep/nested/dir/aa/util.lua" }, fuzzy_paths("util"))

            with_files({ "zz/util.lua", "aa/util.lua" })
            assert.same({ "aa/util.lua", "zz/util.lua" }, fuzzy_paths("util"))
        end)

        it("keeps the best candidate even when it is scanned last (S2-1 #6)", function()
            local files = {}
            for i = 1, 150 do
                -- "nam" only matches across the "/": neither the directory nor
                -- the file basename alone matches, so the basename tier can
                -- never fill the window and both tiers are exercised.
                files[i] = string.format("na/me_%03d.txt", i)
            end
            files[#files + 1] = "zz/name.txt" -- the best candidate, deliberately last
            with_files(files)

            local got = fuzzy_paths("nam")
            assert.same(100, #got)
            assert.same("zz/name.txt", got[1])
        end)

        it("keeps a 121st candidate scanned last when the window overflows (M2)", function()
            -- 120 top-level files (no directory at all, so the directory tier
            -- cannot interfere), each scoring 82 on the basename.
            local files = {}
            for i = 1, 120 do
                files[i] = string.format("a1b1c1_%03d.md", i)
            end
            -- Scanned LAST. Its basename is not a pass-1 prefix of "abc" (that
            -- would exclude it from the window), but it scores 68 + 24 = 92,
            -- above every 82 above, so only a score window can keep it.
            files[#files + 1] = "x_abc.md"
            with_files(files)

            local got = fuzzy_paths("abc")
            assert.same(100, #got)
            assert.same("x_abc.md", got[1])
            -- A first-100 window keeps _001.._100 and drops _120 only by scan
            -- order; a score window keeps the best 100 and drops _101.._120.
            assert.False(contains(got, "a1b1c1_120.md"))
        end)

        it("keeps exactly 100 and drops the worst (S2-1 #7)", function()
            local files = {}
            for i = 1, 101 do
                files[i] = string.format("dir%03d/needle_%03d.txt", i, i)
            end
            with_files(files)

            local got = fuzzy_paths("needle")
            assert.same(100, #got)
            assert.same("dir001/needle_001.txt", got[1])
            assert.False(contains(got, "dir101/needle_101.txt"))
        end)

        it("is smart-case in three grades (S2-1 #8)", function()
            with_files({ "src/Init.lua", "src/init.lua", "src/INIT.lua" })
            assert.True(contains(fuzzy_paths("init"), "src/Init.lua"))
            assert.False(contains(fuzzy_paths("Init"), "src/init.lua"))
            assert.False(contains(fuzzy_paths("INIT"), "src/Init.lua"))
            assert.True(contains(fuzzy_paths("INIT"), "src/INIT.lua"))
        end)

        it("keeps a one-character query to basename hits once the window fills (S2-1 #9)", function()
            local files = {}
            for i = 1, 120 do
                files[i] = string.format("dir%03d/qux_%03d.txt", i, i)
            end
            -- Matches "q" only through its path, never through a basename.
            files[#files + 1] = "abc/q_dir/zzz.txt"
            with_files(files)

            local got = fuzzy_paths("q")
            assert.same(100, #got)
            assert.False(contains(got, "abc/q_dir/zzz.txt"))
        end)

        it("keeps the dirs-first prefix order for a slash query (S2-1 #10)", function()
            with_files({ "lua/pi/ui/chat/init.lua", "lua/pi/init.lua", "lua/pi/rank.lua" })
            local got = run("lua/pi/")
            local shape = {}
            for _, item in ipairs(got) do
                shape[#shape + 1] = { item[1], item[2], item[3] }
            end
            assert.same({
                { "lua/pi/ui/", "dir", false },
                { "lua/pi/init.lua", "file", false },
                { "lua/pi/rank.lua", "file", false },
            }, shape)
        end)

        it("hands a descending score to fuzzy items and nil to prefix items (S2-1 #11)", function()
            with_files({ "init.lua", "lua/pi/init.lua", "tests/init_helper.lua" })
            local got = run("init")
            assert.same({ "init.lua", "file", false }, { got[1][1], got[1][2], got[1][3] })
            assert.is_nil(got[1][4].score)

            local scores = {}
            for i = 2, #got do
                local score = got[i][4].score
                assert.same("number", type(score))
                scores[#scores + 1] = score
            end
            assert.True(#scores >= 2)
            for i = 2, #scores do
                assert.True(scores[i - 1] >= scores[i], "scores must not increase")
            end
        end)

        it("matches multi-byte paths byte-exactly (S2-1 #12)", function()
            assert.same(#"测试.md", #("测试.md"):lower())
            with_files({ "docs/测试.md" })
            local got = run("测试")
            assert.same(1, #got)
            assert.same("docs/测试.md", got[1][1])
            -- 132 for the basename run (see the unit spec) + NAME_BONUS.
            assert.same(132 + Rank.NAME_BONUS, got[1][4].score)
        end)

        it("offers a matching directory as a dir item (S2-1 #13)", function()
            with_files({
                "lua/pi/ui/chat/init.lua",
                "lua/pi/ui/chat/history.lua",
                "lua/pi/ui/dialog/init.lua",
            })
            local got = run("chat")
            local found = nil
            for _, item in ipairs(got) do
                if item[1] == "lua/pi/ui/chat/" then
                    found = item
                end
            end
            assert.is_not_nil(found)
            assert.same("dir", found[2])
            assert.True(found[3])
            assert.same("/", found[1]:sub(-1))
            assert_no_duplicates(got)
        end)

        it("never emits the same path twice (S2-1 #14)", function()
            with_files({ "init.lua", "lua/pi/init.lua", "lua/pi/ui/chat/init.lua", "tests/init_spec.lua" })
            local got = run("init")
            assert.True(#got > 2)
            assert_no_duplicates(got)
        end)

        it("emits a pass-1 directory once (S2-1 #15)", function()
            with_files({ "lua/a/x.lua", "lua/a/y.lua", "lua/b/z.lua" })
            local got = run("lua/")
            local shape = {}
            for _, item in ipairs(got) do
                shape[#shape + 1] = { item[1], item[2], item[3] }
            end
            assert.same({
                { "lua/a/", "dir", false },
                { "lua/b/", "dir", false },
            }, shape)
            assert_no_duplicates(got)
        end)

        it("pins the name bonus arithmetically for a basename-only hit (M1 name bonus)", function()
            local files = { "deep/nested/init.lua" }
            with_files(files)
            local got = run("init")
            assert.same(1, #got)
            -- Derive the base from Rank.score instead of hardcoding the total:
            -- the assertion must fail iff NAME_BONUS changes.
            local base = Rank.score("init.lua", "deep/nested/init.lua", Rank.memo(files).files.bstart[1], "init")
            assert.is_not_nil(base)
            assert.same(base + Rank.NAME_BONUS, got[1][4].score)
            -- The delta pins the arithmetic itself: it moves when NAME_BONUS
            -- moves, independently of the constant assertion below.
            assert.same(24, got[1][4].score - base)
            assert.same(24, Rank.NAME_BONUS)
        end)

        it("pins NAME_EXACT as a replacement, not an added name bonus (M1 name bonus)", function()
            local files = { "lua/pi/chat" }
            with_files(files)
            local got = run("chat")
            assert.same(1, #got)
            local base = Rank.score("chat", "lua/pi/chat", Rank.memo(files).files.bstart[1], "chat")
            assert.is_not_nil(base)
            assert.same(base + Rank.NAME_EXACT, got[1][4].score)
            assert.same(72, got[1][4].score - base)
            assert.same(72, Rank.NAME_EXACT)
            assert.True(
                got[1][4].score ~= base + Rank.NAME_BONUS + Rank.NAME_EXACT,
                "NAME_EXACT replaces NAME_BONUS, it is not additive"
            )
        end)

        it("adds no fuzzy items to a slash query under a known prefix (S2-1 #16)", function()
            with_files({
                "lua/pi/init.lua",
                "lua/pi/rank.lua",
                "lua/pi/ui/chat/init.lua",
                "lua/pi/ui/dialog/init.lua",
            })
            for _, query in ipairs({ "lua/", "lua/pi/" }) do
                local got = run(query)
                assert.True(#got > 0)
                for _, item in ipairs(got) do
                    assert.False(item[3], "unexpected fuzzy item " .. item[1] .. " for " .. query)
                end
            end
        end)
    end)
end)
