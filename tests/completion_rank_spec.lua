--- Unit tests for the pure ranking primitives (pi.completion.rank).
---
--- The expected numbers were computed by hand from the constants BEFORE the
--- implementation existed; they are the contract, not a recording of behavior.
---
--- `score()` tries TWO greedy alignments and keeps the better one: a forward
--- scan anchored on the earliest occurrence of the first query byte, and a
--- backwards scan anchored on the last occurrence of the last query byte. Every
--- whole-path expectation below therefore names which alignment wins and its own
--- arithmetic — "the forward scan alone" is exactly the regression a forwards-only
--- implementation would bring back.
describe("completion rank", function()
    local Rank = require("pi.completion.rank")

    describe("score", function()
        it("rewards a basename-anchored run: 32 + (16+4)*3", function()
            assert.same(92, Rank.score("init.lua", "init.lua", 0, "init"))
        end)

        it("scores a basename slice like a segment start", function()
            -- off = 7 is the basename start in "lua/pi/init.lua"; the byte before
            -- the first match is "/", so the slice earns 32 + (16+4)*3 = 92 ...
            assert.same(92, Rank.score("init.lua", "lua/pi/init.lua", 7, "init"))
            -- ... and the whole path earns the SAME 92, because the backwards scan
            -- reaches that very run from the last byte: 16 + 8*2 (the "i" after
            -- the "/" of "pi/", doubled) + 20*3 ("n", "i", "t" adjacent) = 92.
            -- The whole path is NOT score-deficient any more; tier A's reason to
            -- exist is the +NAME_BONUS/+NAME_EXACT bias, not this gap.
            assert.same(92, Rank.score("lua/pi/init.lua", "lua/pi/init.lua", 0, "init"))
        end)

        it("still charges the whole path when neither anchor can reach the run", function()
            -- "pi/init.txt", needle "init". The basename slice is the clean
            -- segment-start run: 16 + 8*2 + 20*3 = 92.
            assert.same(92, Rank.score("init.txt", "pi/init.txt", 3, "init"))
            -- The whole path cannot recover it, because neither anchor lands on
            -- the run: the forward anchor is the "i" of "pi/" (no boundary
            -- bonus), leaving 16 + (16-4) + 20 + 20 = 68 for the two bytes the
            -- "n" has to cross ...
            -- ... and the backwards anchor is the LAST byte of the haystack, the
            -- "t" of ".txt", which forces a 4-byte gap: 16 + (16-6) + 20 +
            -- 28 ("i" right after "/": 16 + 8 + 4) = 74, plus the doubled start
            -- bonus 8 = 82. Best of the two is 82 < 92, so on this shape the
            -- basename tier really does buy points.
            assert.same(82, Rank.score("pi/init.txt", "pi/init.txt", 0, "init"))
        end)

        it("finds a run the forward scan alone cannot: 68 -> 92 via the backwards pass", function()
            -- "abi/init.lua" for "init". Forward: the earliest "i" is the one in
            -- "abi", which earns no boundary bonus, so the "n" behind the "/"
            -- still costs a 2-byte gap -> 16 + (16-4) + 20 + 20 = 68.
            -- Backwards: it anchors on the "t", and "i", "n", "i" are then all
            -- adjacent -> 16 ("t") + 20 ("i") + 20 ("n") + 28 ("i" right after
            -- "/": 16 + 8 + 4) = 84, plus the doubled start bonus 8 = 92, which
            -- is the run the forward anchor hides. A regression to a forward-only
            -- scan puts 68 back here and fails this line.
            assert.same(92, Rank.score("abi/init.lua", "abi/init.lua", 0, "init"))
        end)

        it("charges GAP_START per gap: 32 + (16-3)*3", function()
            assert.same(71, Rank.score("i1n1i1t", "i1n1i1t", 0, "init"))
        end)

        it("adds a camel bonus", function()
            -- 32 + (16 + 5 - 3): "P" is tripled-free start, "C" follows "i".
            assert.same(50, Rank.score("piconfig", "PiConfig", 0, "pc"))
        end)

        it("adds the word-boundary bonus", function()
            -- 32 + (16 + 6 - 5)
            assert.same(49, Rank.score("foo_bar", "foo_bar", 0, "fb"))
        end)

        it("scores a plain scatter below a word boundary", function()
            -- 32 + (16 - 4)
            assert.same(44, Rank.score("foobar", "foobar", 0, "fb"))
        end)

        it("doubles the first character's boundary bonus", function()
            -- 16 + 2 * 8
            assert.same(32, Rank.score("x", "x", 0, "x"))
        end)

        it("returns nil when the query is not a subsequence", function()
            assert.is_nil(Rank.score("abc", "abc", 0, "abcd"))
            assert.is_nil(Rank.score("abc", "abc", 0, "acb"))
            assert.is_nil(Rank.score("abc", "abc", 0, "z"))
        end)

        it("returns nil for an empty target or query", function()
            assert.is_nil(Rank.score("", "", 0, "a"))
            assert.is_nil(Rank.score("abc", "abc", 0, ""))
        end)

        it("scores multi-byte paths byte by byte", function()
            -- Byte-level lock: "测试" is 6 bytes, every one of them matched, so
            -- 16*6 + 2*8 (path start) + 5*4 (consecutive) = 132.
            assert.same(#"测试.md", #("测试.md"):lower())
            assert.same(132, Rank.score("测试.md", "测试.md", 0, "测试"))
        end)
    end)

    describe("needle", function()
        it("is case-sensitive only for a query with an uppercase byte", function()
            local sensitive, needle = Rank.needle("init")
            assert.same(false, sensitive)
            assert.same("init", needle)
        end)

        it("keeps the case of a mixed-case query", function()
            local sensitive, needle = Rank.needle("Init")
            assert.same(true, sensitive)
            assert.same("Init", needle)
        end)
    end)

    describe("memo", function()
        it("indexes basenames and derives the directory set from the files", function()
            local memo = Rank.memo({ "lua/pi/init.lua", "README.md" })

            assert.same({ "lua/pi/init.lua", "README.md" }, memo.files.paths)
            assert.same({ "init.lua", "README.md" }, memo.files.names)
            assert.same({ "init.lua", "readme.md" }, memo.files.lnames)
            assert.same({ 7, 0 }, memo.files.bstart)

            assert.same({ "lua/", "lua/pi/" }, memo.dirs.paths)
            assert.same({ "lua", "pi" }, memo.dirs.names)
            assert.same({ "lua", "pi" }, memo.dirs.lnames)
            assert.same({ 0, 4 }, memo.dirs.bstart)
        end)

        it("is memoised on the files array's identity", function()
            local files = { "a/b.lua" }
            assert.equal(Rank.memo(files), Rank.memo(files))
            assert.equal(Rank.memo(files), Rank.memo(files))
        end)
    end)

    describe("top", function()
        --- Collect just the scores of a window's list().
        ---@param top pi.CompletionRankTop
        ---@return integer[]
        local function scores(top)
            local out = {}
            for _, entry in ipairs(top:list()) do
                out[#out + 1] = entry.score
            end
            return out
        end

        it("keeps the best N in best-first order", function()
            local top = Rank.top(3)
            for _, score in ipairs({ 5, 9, 7, 1, 8 }) do
                top:push("p" .. score, score)
            end
            assert.same({ 9, 8, 7 }, scores(top))
            assert.True(top:full())
        end)

        it("drops the worst entry once the window is full", function()
            local top = Rank.top(2)
            top:push("a", 1)
            assert.False(top:full())
            top:push("b", 2)
            assert.True(top:full())
            top:push("c", 3)
            assert.same({ 3, 2 }, scores(top))
            top:push("d", 0)
            assert.same({ 3, 2 }, scores(top))
        end)

        it("breaks a score tie on the shorter path", function()
            local top = Rank.top(2)
            top:push("x/y.lua", 50)
            top:push("bb.lua", 50)
            local got = {}
            for _, entry in ipairs(top:list()) do
                got[#got + 1] = entry.path
            end
            assert.same({ "bb.lua", "x/y.lua" }, got)
        end)

        it("breaks a same-length tie lexicographically", function()
            local top = Rank.top(2)
            top:push("b.lua", 50)
            top:push("a.lua", 50)
            local got = {}
            for _, entry in ipairs(top:list()) do
                got[#got + 1] = entry.path
            end
            assert.same({ "a.lua", "b.lua" }, got)
        end)

        it("never stores anything at capacity 0", function()
            local top = Rank.top(0)
            top:push("a.lua", 10)
            assert.True(top:full())
            assert.same({}, top:list())
        end)
    end)
end)
