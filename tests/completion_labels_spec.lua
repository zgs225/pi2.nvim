-- The label shrinker behind @-mention completion (pi.completion.labels).
--
-- Pure string logic on purpose — no UI, no config, no filesystem — so the whole
-- contract is observable here: the basename keeps a directory's trailing "/",
-- a duplicated basename grows one parent segment at a time, `detail` is exactly
-- the prefix the label consumed, and identical inputs settle instead of looping.

local Labels = require("pi.completion.labels")

describe("completion labels", function()
    it("keeps a unique basename and reports the prefix it dropped", function()
        local labels = Labels.unique({ "lua/pi/init.lua", "README.md" })

        assert.same({ label = "init.lua", detail = "lua/pi/" }, labels["lua/pi/init.lua"])
        -- Nothing was dropped for a top-level file, so there is no detail.
        assert.same({ label = "README.md", detail = nil }, labels["README.md"])
    end)

    it("keys the result by the exact input string", function()
        local labels = Labels.unique({ "./lua/pi/init.lua" })

        assert.is_nil(labels["lua/pi/init.lua"])
        assert.same({ label = "init.lua", detail = "./lua/pi/" }, labels["./lua/pi/init.lua"])
    end)

    it("keeps a directory's trailing slash in the label", function()
        local labels = Labels.unique({ "lua/pi/", "lua/pi/init.lua" })

        assert.same({ label = "pi/", detail = "lua/" }, labels["lua/pi/"])
        assert.same({ label = "init.lua", detail = "lua/pi/" }, labels["lua/pi/init.lua"])
    end)

    it("never confuses a file with a same-named directory", function()
        local labels = Labels.unique({ "lua/pi", "lua/pi/" })

        assert.same({ label = "pi", detail = "lua/" }, labels["lua/pi"])
        assert.same({ label = "pi/", detail = "lua/" }, labels["lua/pi/"])
    end)

    it("grows a duplicated basename one parent segment at a time", function()
        local labels = Labels.unique({ "lua/pi/init.lua", "lua/pi/ui/init.lua" })

        assert.same({ label = "pi/init.lua", detail = "lua/" }, labels["lua/pi/init.lua"])
        assert.same({ label = "ui/init.lua", detail = "lua/pi/" }, labels["lua/pi/ui/init.lua"])
    end)

    it("grows to the whole path when the parents collide too", function()
        local labels = Labels.unique({ "a/pi/init.lua", "a/x/pi/init.lua" })

        -- `init.lua` → `pi/init.lua` still collides, so the shorter path runs
        -- out of segments and shows all of it; three are enough for the other.
        assert.same({ label = "a/pi/init.lua", detail = nil }, labels["a/pi/init.lua"])
        assert.same({ label = "x/pi/init.lua", detail = "a/" }, labels["a/x/pi/init.lua"])
    end)

    it("stops a candidate that became unique while its siblings keep growing", function()
        local labels = Labels.unique({ "x/a/p/init.lua", "x/b/p/init.lua", "x/c/init.lua" })

        -- Round 1 makes all three `init.lua`; round 2 separates `c/init.lua`, so
        -- only the two whose parent is also `p` grow a third segment.
        assert.same({ label = "a/p/init.lua", detail = "x/" }, labels["x/a/p/init.lua"])
        assert.same({ label = "b/p/init.lua", detail = "x/" }, labels["x/b/p/init.lua"])
        assert.same({ label = "c/init.lua", detail = "x/" }, labels["x/c/init.lua"])
    end)

    it("grows duplicated directory basenames and keeps the slash", function()
        local labels = Labels.unique({ "lua/pi/components/", "src/pi/components/" })

        -- `components/` then `pi/components/` also collide, so only the whole
        -- path separates them — and the trailing slash survives to the end.
        assert.same({ label = "lua/pi/components/", detail = nil }, labels["lua/pi/components/"])
        assert.same({ label = "src/pi/components/", detail = nil }, labels["src/pi/components/"])
    end)

    it("keeps growing round after round until the labels differ", function()
        local labels = Labels.unique({ "r/a/init.lua", "r/b/a/init.lua", "r/c/b/a/init.lua", "r/d/c/b/a/init.lua" })

        -- A four-round ladder: every round prepends one more parent to the
        -- labels that still collide, and the shortest path runs out first.
        assert.same({ label = "r/a/init.lua", detail = nil }, labels["r/a/init.lua"])
        assert.same({ label = "r/b/a/init.lua", detail = nil }, labels["r/b/a/init.lua"])
        assert.same({ label = "r/c/b/a/init.lua", detail = nil }, labels["r/c/b/a/init.lua"])
        assert.same({ label = "d/c/b/a/init.lua", detail = "r/" }, labels["r/d/c/b/a/init.lua"])
    end)

    it("returns an empty table for no candidates", function()
        assert.same({}, Labels.unique({}))
    end)

    it("does not loop or error on identical paths", function()
        local labels = Labels.unique({ "a/pi/init.lua", "a/pi/init.lua" })

        -- The caller handed us the same path twice, which is a bug on their
        -- side: the behaviour is unspecified, but it must terminate on the
        -- whole path and must not raise.
        assert.same({ label = "a/pi/init.lua", detail = nil }, labels["a/pi/init.lua"])
    end)
end)
