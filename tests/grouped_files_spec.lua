-- Pure unit specs for the per-file edit ledger helpers in
-- lua/pi/ui/chat/tools.lua: line counts, diffstat strings, per-file stats,
-- common-directory prefix, and the per-file aggregation of a run's members.
--
-- These are buffer-free on purpose: the grouped pinned view is built from
-- them on every refresh, and the integration behavior is pinned separately in
-- tests/grouped_pinned_files_spec.lua.

local Tools = require("pi.ui.chat.tools")

describe("grouped per-file ledger helpers", function()
    describe("edit_counts", function()
        it("counts added/removed lines of an edit's replacements", function()
            local counts = Tools.edit_counts("edit", {
                edits = {
                    { oldText = "one", newText = "two" },
                    { oldText = "three\nfour", newText = "five" },
                },
            })
            -- first: +1 -1; second: +1 -2
            assert.are.same({ added = 2, removed = 3 }, counts)
        end)

        it("accepts the legacy top-level oldText/newText pair", function()
            assert.are.same({ added = 1, removed = 1 }, Tools.edit_counts("edit", { oldText = "a", newText = "b" }))
        end)

        it("answers zero counts for a no-op edit", function()
            assert.are.same(
                { added = 0, removed = 0 },
                Tools.edit_counts("edit", { edits = { { oldText = "same", newText = "same" } } })
            )
        end)

        it("counts a write's content lines as added", function()
            assert.are.same({ added = 3, removed = 0 }, Tools.edit_counts("write", { content = "l1\nl2\nl3\n" }))
            assert.are.same({ added = 2, removed = 0 }, Tools.edit_counts("write", { content = "a\r\nb" }))
        end)

        it("answers zero counts for nil, whitespace-only and malformed input", function()
            local zero = { added = 0, removed = 0 }
            assert.are.same(zero, Tools.edit_counts("write", { content = "" }))
            assert.are.same(zero, Tools.edit_counts("write", { content = "  \n\t\n" }))
            assert.are.same(zero, Tools.edit_counts("write", { content = nil }))
            assert.are.same(zero, Tools.edit_counts("edit", { edits = "nope" }))
            assert.are.same(zero, Tools.edit_counts("edit", { edits = { {} } }))
            assert.are.same(zero, Tools.edit_counts("edit", nil))
        end)

        it("answers zero counts for an unknown tool", function()
            assert.are.same({ added = 0, removed = 0 }, Tools.edit_counts("read", { path = "a.lua" }))
        end)

        it("does not leak a caller's mutation into the memo", function()
            local input = { edits = { { oldText = "a", newText = "b" } } }
            local first = Tools.edit_counts("edit", input)
            assert.are.same({ added = 1, removed = 1 }, first)
            first.added = 999
            first.removed = -7
            local second = Tools.edit_counts("edit", input)
            assert.are.same({ added = 1, removed = 1 }, second)
            assert.is_false(rawequal(first, second), "each call returns a fresh copy")
        end)
    end)

    describe("edit_diffstat", function()
        it("formats one added/one removed line as +1 -1", function()
            assert.are.equal("+1 -1", Tools.edit_diffstat("edit", { edits = { { oldText = "old", newText = "new" } } }))
        end)

        it("formats write content as +N lines", function()
            assert.are.equal("+3 lines", Tools.edit_diffstat("write", { content = "a\nb\nc" }))
        end)

        it("returns nil when there is nothing to count", function()
            assert.is_nil(Tools.edit_diffstat("edit", { edits = { { oldText = "x", newText = "x" } } }))
            assert.is_nil(Tools.edit_diffstat("write", { content = " \t\n" }))
            assert.is_nil(Tools.edit_diffstat("write", nil))
            assert.is_nil(Tools.edit_diffstat("bash", { command = "echo hi" }))
        end)
    end)

    describe("edit_stat", function()
        it("renders a write-only file as +N lines", function()
            assert.are.equal("+3 lines", Tools.edit_stat(3, 1, 0))
            assert.are.equal("+0 lines", Tools.edit_stat(0, 0, 0))
        end)

        it("renders edits with removals as +A -R", function()
            assert.are.equal("+4 -2", Tools.edit_stat(4, 2, 1))
            assert.are.equal("+1 -1", Tools.edit_stat(1, 1, 3))
        end)

        it("renders edits without removals as +A", function()
            assert.are.equal("+4", Tools.edit_stat(4, 0, 2))
        end)
    end)

    describe("common_dir_prefix", function()
        it("returns the shared deep directory prefix with a trailing slash", function()
            assert.are.equal("a/b/", Tools.common_dir_prefix({ "a/b/c.ts", "a/b/d.ts" }))
            assert.are.equal("apps/web/", Tools.common_dir_prefix({ "apps/web/a.ts", "apps/web/lib/b.ts" }))
        end)

        it("counts whole segments only", function()
            assert.are.equal("", Tools.common_dir_prefix({ "a/b/c.ts", "ab/d.ts" }))
            assert.are.equal("", Tools.common_dir_prefix({ "a.ts", "b.ts" }))
        end)

        it("returns empty for fewer than two paths", function()
            assert.are.equal("", Tools.common_dir_prefix({}))
            assert.are.equal("", Tools.common_dir_prefix({ "a/b/c.ts" }))
        end)

        it("keeps a rooted path's leading slash", function()
            assert.are.equal("/x/", Tools.common_dir_prefix({ "/x/a.ts", "/x/b.ts" }))
            assert.are.equal("/", Tools.common_dir_prefix({ "/x/a.ts", "/y/b.ts" }))
        end)

        it("returns empty for mixed relative and rooted paths", function()
            assert.are.equal("", Tools.common_dir_prefix({ "a/b/c.ts", "/a/b/d.ts" }))
            assert.are.equal("a/b/", Tools.common_dir_prefix({ "a/b/c.ts", "a/b/sub/d.ts" }))
        end)
    end)

    describe("group_edits", function()
        local base = "/repo"

        local function edit_member(path, old_text, new_text, is_error)
            return {
                type = "tool",
                name = "edit",
                is_error = is_error,
                input = { path = path, edits = { { oldText = old_text, newText = new_text } } },
            }
        end

        local function write_member(path, content, is_error)
            return {
                type = "tool",
                name = "write",
                is_error = is_error,
                input = { path = path, content = content },
            }
        end

        it("aggregates successful calls per file in first-appearance order", function()
            local members = {
                edit_member("src/a.ts", "a", "a\nb"),
                write_member("/repo/src/b.ts", "l1\nl2\n"),
                edit_member("/repo/src/a.ts", "x\ny", "X"),
                edit_member("src/a.ts", "z", "Z", true),
                edit_member("src/c.ts", "same", "same"),
                write_member("src/d.ts", "  \n"),
                write_member("src/b.ts", "l3\nl4\nl5\n"),
                { type = "tool", name = "read", input = { path = "src/e.ts" } },
            }

            local files = Tools.group_edits(members, base)
            assert.are.equal(2, #files, "only a and b contribute a row")

            local a = files[1]
            assert.are.equal("/repo/src/a.ts", a.path)
            assert.are.equal(1, a.first)
            assert.are.same({ "edit", "edit" }, a.verbs)
            assert.are.equal(2, a.added)
            assert.are.equal(2, a.removed)
            assert.are.equal(0, a.writes)
            assert.are.equal(2, a.edits)

            local b = files[2]
            assert.are.equal("/repo/src/b.ts", b.path)
            assert.are.equal(2, b.first)
            assert.are.same({ "write", "write" }, b.verbs)
            assert.are.equal(5, b.added)
            assert.are.equal(0, b.removed)
            assert.are.equal(2, b.writes)
            assert.are.equal(0, b.edits)
        end)

        it("resolves relative paths against base and merges absolute duplicates", function()
            local files = Tools.group_edits({
                edit_member("src/a.ts", "a", "b"),
                edit_member("/repo/src/a.ts", "c", "d"),
                edit_member("src/sub/../a.ts", "e", "f"),
            }, base)
            assert.are.equal(1, #files)
            assert.are.equal("/repo/src/a.ts", files[1].path)
            assert.are.equal(3, files[1].edits)
            assert.are.equal(3, files[1].added)
            assert.are.equal(3, files[1].removed)
        end)

        it("returns no files for nil or malformed member lists", function()
            assert.are.same({}, Tools.group_edits(nil, base))
            assert.are.same({}, Tools.group_edits("nope", base))
            assert.are.same({}, Tools.group_edits({ { type = "tool", name = "edit", input = {} } }, base))
        end)
    end)
end)
