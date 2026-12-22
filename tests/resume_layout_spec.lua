-- :PiResume row layout — partitions per checkout, group titles, flat fallback.
--
-- `lua/pi/sessions/resume_layout.lua` is the single place that decides the
-- resume picker's rows: which checkout a session belongs to, when (and how) the
-- list is split into titled partitions, and what a query keeps. Both backends
-- (telescope and vim.ui.select) render its output, so these specs drive it with
-- plain fake items — no git, no telescope, no picker.

local Layout = require("pi.sessions.resume_layout")

local MAIN = "/repo"
local AUTH = MAIN .. "/.worktrees/fix-auth"
local POLISH = MAIN .. "/.worktrees/polish"

---@class FakeWorktree
---@field name string
---@field path string

---@param name string
---@return FakeWorktree
local function wt(name)
    return { name = name, path = MAIN .. "/.worktrees/" .. name }
end

---@param path string
---@param date string
---@param modified number
---@param label string
---@param worktree? FakeWorktree
---@return pi.SessionSelectItem
local function item(path, date, modified, label, worktree)
    ---@type pi.SessionSelectItem
    local entry = {
        file = path,
        session = {
            path = path,
            timestamp = date .. "T10:00:00.000Z",
            modified = modified,
            first_message = "",
            name = label,
        },
        cwd = worktree and worktree.path or MAIN,
    }
    if worktree then
        entry.worktree = worktree.name
        entry.worktree_info = {
            kind = "linked",
            name = worktree.name,
            path = worktree.path,
            repo_root = MAIN,
        }
    end
    return entry
end

--- Picker item with independent session label fields and checkout metadata.
---@param opts { file: string, name?: string, first_message?: string, date?: string, modified?: number, worktree?: FakeWorktree, repo_root?: string }
---@return pi.SessionSelectItem
local function entry(opts)
    local worktree = opts.worktree
    local cwd = worktree and worktree.path or MAIN
    ---@type pi.SessionSelectItem
    local e = {
        file = opts.file,
        session = {
            path = opts.file,
            timestamp = (opts.date or "2025-06-01") .. "T10:00:00.000Z",
            modified = opts.modified or 0,
            first_message = opts.first_message or "",
        },
        cwd = cwd,
    }
    if opts.name ~= nil then
        e.session.name = opts.name
    end
    if worktree then
        e.worktree = worktree.name
        e.worktree_info = {
            kind = "linked",
            name = worktree.name,
            path = worktree.path,
            repo_root = opts.repo_root or MAIN,
        }
    end
    return e
end

--- Two sessions in the main checkout only.
---@return pi.SessionSelectItem[]
local function main_items()
    return {
        item("/sessions/main-a.jsonl", "2025-06-01", 300, "main a"),
        item("/sessions/main-b.jsonl", "2025-06-02", 100, "main b"),
    }
end

--- Main checkout plus two managed worktrees (three partitions).
---@return pi.SessionSelectItem[]
local function mixed_items()
    local items = main_items()
    vim.list_extend(items, {
        item("/sessions/auth-a.jsonl", "2025-06-03", 400, "auth a", wt("fix-auth")),
        item("/sessions/auth-b.jsonl", "2025-06-04", 200, "auth b", wt("fix-auth")),
        item("/sessions/polish-a.jsonl", "2025-06-05", 500, "polish a", wt("polish")),
    })
    return items
end

--- Row texts, with group rows marked so the partition boundaries stay visible.
---@param rows pi.ResumeRow[]
---@return string[]
local function summary(rows)
    local out = {}
    for _, row in ipairs(rows) do
        out[#out + 1] = row.kind == "group" and ("group:" .. row.text) or row.text
    end
    return out
end

describe("pi resume layout", function()
    it("returns today's flat rows below the threshold (same text, same order)", function()
        local items = main_items()
        local rows, count = Layout.rows(items, { repo_name = "pi2.nvim" })

        assert.equals(1, count)
        assert.are.same({ "2025-06-01  main a", "2025-06-02  main b" }, summary(rows))
        for _, row in ipairs(rows) do
            assert.equals("session", row.kind)
            assert.equals("main", row.partition)
            assert.is_nil(row.title, "flat rows carry no title")
        end
        -- Incoming order, exactly like the pre-partition picker.
        assert.equals(items[1], rows[1].item)
        assert.equals(items[2], rows[2].item)
    end)

    it("stays flat for a single worktree and never appends a worktree suffix", function()
        local items = {
            item("/sessions/auth-a.jsonl", "2025-06-03", 400, "auth a", wt("fix-auth")),
            item("/sessions/auth-b.jsonl", "2025-06-04", 200, "auth b", wt("fix-auth")),
        }
        local rows, count = Layout.rows(items, { repo_name = "pi2.nvim" })

        assert.equals(1, count)
        assert.are.same({ "2025-06-03  auth a", "2025-06-04  auth b" }, summary(rows))
        assert.equals(AUTH, rows[1].partition)
        assert.is_nil(rows[1].title)
    end)

    it("groups under one title per checkout once two partitions exist", function()
        local rows, count = Layout.rows(mixed_items(), { repo_name = "pi2.nvim" })

        assert.equals(3, count)
        assert.are.same({
            -- partitions by newest session: polish (500), fix-auth (400), main (300)
            "group:󰙅 polish",
            "2025-06-05  polish a",
            "group:󰙅 fix-auth",
            "2025-06-03  auth a",
            "2025-06-04  auth b",
            "group:pi2.nvim",
            "2025-06-01  main a",
            "2025-06-02  main b",
        }, summary(rows))

        -- Linked worktrees carry the glyph and the worktree flag; the main
        -- checkout is titled with the repository name.
        assert.equals("group", rows[1].kind)
        assert.is_true(rows[1].worktree)
        assert.equals(POLISH, rows[1].partition)
        assert.equals("group", rows[6].kind)
        assert.is_false(rows[6].worktree)
        assert.equals("main", rows[6].partition)
        assert.is_nil(rows[2].title, "session rows carry no title")
    end)

    it("falls back to the repository root name for the main partition", function()
        local rows = Layout.rows(mixed_items())

        -- No repo_name: the worktree records name their repository root.
        assert.equals("group:repo", summary(rows)[6])
    end)

    it("puts the current checkout's partition first, then the rest by recency", function()
        -- polish (500) is the newest checkout, fix-auth (400) second, main (300)
        -- last — but the caller runs in fix-auth, so that partition leads.
        local rows = Layout.rows(mixed_items(), {
            repo_name = "pi2.nvim",
            current = { cwd = AUTH, repo_root = MAIN },
        })

        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-03  auth a",
            "2025-06-04  auth b",
            "group:󰙅 polish",
            "2025-06-05  polish a",
            "group:pi2.nvim",
            "2025-06-01  main a",
            "2025-06-02  main b",
        }, summary(rows))
    end)

    it("resolves a current directory inside a checkout and picks the deepest match", function()
        local items = mixed_items()

        -- A subdirectory belongs to its checkout, with a trailing slash or not.
        local rows = Layout.rows(items, {
            repo_name = "pi2.nvim",
            current = { cwd = AUTH .. "/lua/pi/", repo_root = MAIN },
        })
        assert.equals("group:󰙅 fix-auth", summary(rows)[1])

        -- Main checkout: the anchor only reaches it through the repository root.
        rows = Layout.rows(items, {
            repo_name = "pi2.nvim",
            current = { cwd = MAIN .. "/lua", repo_root = MAIN },
        })
        assert.are.same({
            "group:pi2.nvim",
            "2025-06-01  main a",
            "2025-06-02  main b",
            "group:󰙅 polish",
            "2025-06-05  polish a",
            "group:󰙅 fix-auth",
            "2025-06-03  auth a",
            "2025-06-04  auth b",
        }, summary(rows))
    end)

    it("keeps the recency order when the current directory is outside every checkout", function()
        local rows = Layout.rows(mixed_items(), {
            repo_name = "pi2.nvim",
            current = { cwd = "/elsewhere/project", repo_root = "/elsewhere/repo" },
        })

        -- The whole order, not just the leader: with no anchor hit the pin must
        -- not disturb any pair, so this pure-recency ladder is the half the
        -- e2e (which always runs inside a checkout) cannot see.
        assert.are.same({
            "group:󰙅 polish",
            "2025-06-05  polish a",
            "group:󰙅 fix-auth",
            "2025-06-03  auth a",
            "2025-06-04  auth b",
            "group:pi2.nvim",
            "2025-06-01  main a",
            "2025-06-02  main b",
        }, summary(rows))
    end)

    it("keeps the current partition first while a query filters", function()
        local rows = Layout.rows(mixed_items(), {
            repo_name = "pi2.nvim",
            current = { cwd = AUTH, repo_root = MAIN },
            query = "polish",
        })

        -- Only the matching partition survives: the current one is not shown
        -- as a ghost title, and the order stays the same as with no query.
        assert.are.same({ "group:󰙅 polish", "2025-06-05  polish a" }, summary(rows))
    end)

    it("orders equal mtimes by session file path, keeping newest first", function()
        local items = {
            item("/sessions/b.jsonl", "2025-06-01", 100, "b session"),
            item("/sessions/a.jsonl", "2025-06-02", 100, "a session"),
            item("/sessions/auth.jsonl", "2025-06-03", 200, "auth", wt("fix-auth")),
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim" })

        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-03  auth",
            "group:pi2.nvim",
            "2025-06-02  a session",
            "2025-06-01  b session",
        }, summary(rows))
    end)

    it("renders the first message or (empty) when a session has no name", function()
        local items = {
            {
                file = "/sessions/first.jsonl",
                session = {
                    path = "/sessions/first.jsonl",
                    timestamp = "2025-06-01T10:00:00.000Z",
                    modified = 10,
                    first_message = "hello there",
                },
            },
            {
                file = "/sessions/empty.jsonl",
                session = {
                    path = "/sessions/empty.jsonl",
                    timestamp = "2025-06-02T10:00:00.000Z",
                    modified = 20,
                    first_message = "",
                },
            },
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim" })

        assert.are.same({ "2025-06-01  hello there", "2025-06-02  (empty)" }, summary(rows))
    end)

    it("renders … for a header-only pending session and keeps (empty) once filled", function()
        local pending = {
            path = "/sessions/pending.jsonl",
            timestamp = "2025-06-03T10:00:00.000Z",
            modified = 30,
            first_message = "",
            _pending = true,
        }
        assert.equals("2025-06-03  …", Layout.format_session(pending))
        -- Once the fill lands (`_pending = nil`), the historical placeholder
        -- returns for a truly empty transcript.
        pending._pending = nil
        assert.equals("2025-06-03  (empty)", Layout.format_session(pending))

        local empty = {
            path = "/sessions/empty.jsonl",
            timestamp = "2025-06-03T10:00:00.000Z",
            modified = 20,
            first_message = "",
        }
        local loading = {
            file = "/sessions/pending.jsonl",
            session = {
                path = "/sessions/pending.jsonl",
                timestamp = "2025-06-03T10:00:00.000Z",
                modified = 30,
                first_message = "",
                _pending = true,
            },
        }
        local empty_item = { file = "/sessions/empty.jsonl", session = empty }
        local items = { loading, empty_item }

        -- While loading, a query does not accidentally match `(empty)`.
        assert.are.same(
            { "2025-06-03  (empty)" },
            summary(Layout.rows(items, { repo_name = "pi2.nvim", query = "(empty)" }))
        )
        assert.are.same(
            { "2025-06-03  …", "2025-06-03  (empty)" },
            summary(Layout.rows(items, { repo_name = "pi2.nvim" }))
        )
    end)

    it("keeps a title for a partition the query narrows to, and drops empty ones", function()
        local items = mixed_items()

        local rows, count = Layout.rows(items, { repo_name = "pi2.nvim", query = "auth b" })
        assert.equals(3, count, "the threshold counts the unfiltered partitions")
        assert.are.same({ "group:󰙅 fix-auth", "2025-06-04  auth b" }, summary(rows))

        rows = Layout.rows(items, { repo_name = "pi2.nvim", query = "nothing-matches-this" })
        assert.are.same({}, summary(rows))
    end)

    it("matches a worktree name, the partition title and the checkout path", function()
        local items = mixed_items()

        -- Worktree name, case-insensitively.
        assert.are.same(
            { "group:󰙅 polish", "2025-06-05  polish a" },
            summary(Layout.rows(items, {
                repo_name = "pi2.nvim",
                query = "POLISH",
            }))
        )

        -- Main partition title (the repository name).
        assert.are.same(
            { "group:pi2.nvim", "2025-06-01  main a", "2025-06-02  main b" },
            summary(Layout.rows(items, { repo_name = "pi2.nvim", query = "pi2.nvim" }))
        )

        -- Checkout path.
        assert.are.same(
            { "group:󰙅 fix-auth", "2025-06-03  auth a", "2025-06-04  auth b" },
            summary(Layout.rows(items, { repo_name = "pi2.nvim", query = "/.worktrees/fix-auth" }))
        )
    end)

    it("filters the flat list too", function()
        local rows, count = Layout.rows(main_items(), { repo_name = "pi2.nvim", query = "main b" })

        assert.equals(1, count)
        assert.are.same({ "2025-06-02  main b" }, summary(rows))
    end)

    it("lets opts.threshold override when the list is split", function()
        -- Higher than the partition count: flat, incoming order.
        local rows, count = Layout.rows(mixed_items(), { repo_name = "pi2.nvim", threshold = 4 })
        assert.equals(3, count)
        assert.are.same({
            "2025-06-01  main a",
            "2025-06-02  main b",
            "2025-06-03  auth a",
            "2025-06-04  auth b",
            "2025-06-05  polish a",
        }, summary(rows))

        -- Threshold 1 titles even a single partition.
        local grouped = Layout.rows(main_items(), { repo_name = "pi2.nvim", threshold = 1 })
        assert.are.same({ "group:pi2.nvim", "2025-06-01  main a", "2025-06-02  main b" }, summary(grouped))
    end)

    it("orders empty-query groups by newest, then title, then partition key", function()
        local items = {
            entry({
                file = "/s/r1.jsonl",
                name = "r1",
                date = "2025-06-01",
                modified = 100,
                worktree = { name = "zeta", path = MAIN .. "/.worktrees/zeta" },
            }),
            entry({
                file = "/s/r2.jsonl",
                name = "r2",
                date = "2025-06-02",
                modified = 100,
                worktree = { name = "alpha", path = MAIN .. "/.worktrees/alpha" },
            }),
            entry({
                file = "/s/r3.jsonl",
                name = "r3",
                date = "2025-06-03",
                modified = 100,
                worktree = { name = "dup", path = MAIN .. "/.worktrees/b-dup" },
            }),
            entry({
                file = "/s/r4.jsonl",
                name = "r4",
                date = "2025-06-04",
                modified = 100,
                worktree = { name = "dup", path = MAIN .. "/.worktrees/a-dup" },
            }),
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim" })

        assert.are.same({
            "group:󰙅 alpha",
            "2025-06-02  r2",
            "group:󰙅 dup",
            "2025-06-04  r4",
            "group:󰙅 dup",
            "2025-06-03  r3",
            "group:󰙅 zeta",
            "2025-06-01  r1",
        }, summary(rows))
    end)

    it("orders worktree name matches by exact, prefix, word-segment, then substring (case-insensitive)", function()
        local base = MAIN .. "/.worktrees/"
        local items = {
            entry({
                file = "/s/exact.jsonl",
                name = "s exact",
                modified = 10,
                worktree = { name = "auth", path = base .. "exact" },
            }),
            entry({
                file = "/s/prefix.jsonl",
                name = "s prefix",
                modified = 20,
                worktree = { name = "auth-tools", path = base .. "prefix" },
            }),
            entry({
                file = "/s/seg.jsonl",
                name = "s seg",
                modified = 30,
                worktree = { name = "fix-auth", path = base .. "seg" },
            }),
            entry({
                file = "/s/sub.jsonl",
                name = "s sub",
                modified = 40,
                worktree = { name = "myauthflow", path = base .. "sub" },
            }),
            entry({
                file = "/s/other.jsonl",
                name = "s other",
                modified = 100,
                worktree = { name = "other", path = base .. "other" },
            }),
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim", query = "AUTH" })

        assert.are.same({
            "group:󰙅 auth",
            "2025-06-01  s exact",
            "group:󰙅 auth-tools",
            "2025-06-01  s prefix",
            "group:󰙅 fix-auth",
            "2025-06-01  s seg",
            "group:󰙅 myauthflow",
            "2025-06-01  s sub",
        }, summary(rows))
    end)

    it("treats every documented word separator as a word-segment match", function()
        local base = MAIN .. "/.worktrees/"
        local items = {
            entry({
                file = "/s/1.jsonl",
                name = "one",
                modified = 10,
                worktree = { name = "fix_auth", path = base .. "one" },
            }),
            entry({
                file = "/s/2.jsonl",
                name = "two",
                modified = 10,
                worktree = { name = "fix.auth", path = base .. "two" },
            }),
            entry({
                file = "/s/3.jsonl",
                name = "three",
                modified = 10,
                worktree = { name = "fix auth", path = base .. "three" },
            }),
            entry({
                file = "/s/4.jsonl",
                name = "four",
                modified = 10,
                worktree = { name = "fix/auth", path = base .. "four" },
            }),
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim", query = "auth" })

        -- All four are tier 2, so equal relevance falls through to title asc.
        assert.are.same({
            "group:󰙅 fix auth",
            "2025-06-01  three",
            "group:󰙅 fix.auth",
            "2025-06-01  two",
            "group:󰙅 fix/auth",
            "2025-06-01  four",
            "group:󰙅 fix_auth",
            "2025-06-01  one",
        }, summary(rows))
    end)

    it("expands a group-name match to every session newest first even when no label matches", function()
        local auth = wt("fix-auth")
        local items = {
            entry({ file = "/s/old.jsonl", name = "alpha", modified = 10, worktree = auth }),
            entry({ file = "/s/new.jsonl", name = "beta", modified = 30, worktree = auth }),
            entry({ file = "/s/mid.jsonl", name = "gamma", modified = 20, worktree = auth }),
            entry({ file = "/s/main.jsonl", name = "unrelated", modified = 100 }),
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim", query = "fix-auth" })

        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-01  beta",
            "2025-06-01  gamma",
            "2025-06-01  alpha",
        }, summary(rows))
    end)

    it("shows only matching sessions, ordered by label tier then recency", function()
        local auth = wt("fix-auth")
        local polish = wt("polish")
        local items = {
            entry({ file = "/s/auth-exact.jsonl", name = "deploy", modified = 5, worktree = auth }),
            entry({ file = "/s/auth-prefix.jsonl", name = "deploy notes", modified = 40, worktree = auth }),
            entry({ file = "/s/auth-word.jsonl", name = "re-deploy", modified = 30, worktree = auth }),
            entry({ file = "/s/auth-sub.jsonl", name = "mydeployment", modified = 20, worktree = auth }),
            entry({ file = "/s/auth-other.jsonl", name = "unrelated", modified = 50, worktree = auth }),
            entry({ file = "/s/polish-prefix.jsonl", name = "deploy later", modified = 100, worktree = polish }),
            entry({ file = "/s/polish-other.jsonl", name = "unrelated stuff", modified = 200, worktree = polish }),
            entry({ file = "/s/main-word.jsonl", name = "hot-deploy", modified = 300 }),
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim", query = "deploy" })

        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-01  deploy",
            "2025-06-01  deploy notes",
            "2025-06-01  re-deploy",
            "2025-06-01  mydeployment",
            "group:󰙅 polish",
            "2025-06-01  deploy later",
            "group:pi2.nvim",
            "2025-06-01  hot-deploy",
        }, summary(rows))
    end)

    it("ranks a worktree name/path match above a newer current-checkout session-only match", function()
        local polish = wt("polish")
        local auth = wt("fix-auth")
        local items = {
            entry({ file = "/s/main-a.jsonl", name = "polish notes", modified = 9999 }),
            entry({ file = "/s/main-b.jsonl", name = "/.worktrees/fix-auth notes", modified = 9998 }),
            entry({ file = "/s/polish.jsonl", name = "beta", modified = 10, worktree = polish }),
            entry({ file = "/s/auth.jsonl", name = "gamma", modified = 20, worktree = auth }),
        }
        local opts = {
            repo_name = "pi2.nvim",
            current = { cwd = MAIN, repo_root = MAIN },
        }

        assert.are.same({
            "group:󰙅 polish",
            "2025-06-01  beta",
            "group:pi2.nvim",
            "2025-06-01  polish notes",
        }, summary(Layout.rows(items, vim.tbl_extend("force", opts, { query = "polish" }))))

        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-01  gamma",
            "group:pi2.nvim",
            "2025-06-01  /.worktrees/fix-auth notes",
        }, summary(Layout.rows(items, vim.tbl_extend("force", opts, { query = "/.worktrees/fix-auth" }))))
    end)

    it("pins the current checkout on empty queries and only uses it as a tie-break under a query", function()
        local base = MAIN .. "/.worktrees/"
        local items = {
            entry({
                file = "/s/auth.jsonl",
                name = "a session",
                modified = 10,
                worktree = { name = "auth", path = base .. "auth" },
            }),
            entry({
                file = "/s/tools.jsonl",
                name = "tools session",
                modified = 20,
                worktree = { name = "auth-tools", path = base .. "auth-tools" },
            }),
            entry({
                file = "/s/other.jsonl",
                name = "other session",
                modified = 50,
                worktree = { name = "auth-other", path = base .. "auth-other" },
            }),
            entry({
                file = "/s/fix.jsonl",
                name = "fix session",
                modified = 30,
                worktree = { name = "fix-auth", path = base .. "fix-auth" },
            }),
        }
        local opts = {
            repo_name = "pi2.nvim",
            current = { cwd = base .. "auth-tools", repo_root = MAIN },
        }

        assert.are.same({
            "group:󰙅 auth-tools",
            "2025-06-01  tools session",
            "group:󰙅 auth-other",
            "2025-06-01  other session",
            "group:󰙅 fix-auth",
            "2025-06-01  fix session",
            "group:󰙅 auth",
            "2025-06-01  a session",
        }, summary(Layout.rows(items, opts)))

        assert.are.same({
            "group:󰙅 auth",
            "2025-06-01  a session",
            "group:󰙅 auth-tools",
            "2025-06-01  tools session",
            "group:󰙅 auth-other",
            "2025-06-01  other session",
            "group:󰙅 fix-auth",
            "2025-06-01  fix session",
        }, summary(Layout.rows(items, vim.tbl_extend("force", opts, { query = "auth" }))))
    end)

    it("matches checkout paths only with a slash and differing basenames as lowest-tier aliases", function()
        local repo = "/workspace/myrepo"
        local base = repo .. "/.worktrees/"
        local fix = { name = "fix-auth", path = base .. "fix-auth" }
        local items = {
            entry({ file = "/s/main.jsonl", name = "main one", modified = 100, repo_root = repo }),
            entry({ file = "/s/f1.jsonl", name = "one", modified = 10, worktree = fix, repo_root = repo }),
            entry({ file = "/s/f2.jsonl", name = "two", modified = 20, worktree = fix, repo_root = repo }),
            entry({
                file = "/s/alias.jsonl",
                name = "a session",
                modified = 100,
                worktree = { name = "display-name", path = base .. "branch-alias" },
                repo_root = repo,
            }),
            entry({
                file = "/s/b.jsonl",
                name = "b session",
                modified = 40,
                worktree = { name = "x-branch-alias", path = base .. "wb" },
                repo_root = repo,
            }),
            entry({
                file = "/s/c.jsonl",
                name = "c session",
                modified = 50,
                worktree = { name = "zbranch-aliasx", path = base .. "wc" },
                repo_root = repo,
            }),
        }

        -- Plain query equal to the repo directory name: the main display name
        -- matches, but no worktree is matched merely through its absolute path.
        assert.are.same({
            "group:myrepo",
            "2025-06-01  main one",
        }, summary(Layout.rows(items, { repo_name = "myrepo", query = "myrepo" })))

        -- Slash query matches the checkout path and expands all its sessions.
        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-01  two",
            "2025-06-01  one",
        }, summary(Layout.rows(items, { repo_name = "myrepo", query = "/.worktrees/fix-auth" })))

        -- Alias basename differs from display name: matched as tier 4, below
        -- name tier 2 (word segment) and tier 3 (plain substring).
        assert.are.same({
            "group:󰙅 x-branch-alias",
            "2025-06-01  b session",
            "group:󰙅 zbranch-aliasx",
            "2025-06-01  c session",
            "group:󰙅 display-name",
            "2025-06-01  a session",
        }, summary(Layout.rows(items, { repo_name = "myrepo", query = "branch-alias" })))
    end)

    it("does not search session dates but still searches name and first_message", function()
        local auth = wt("fix-auth")
        local items = {
            entry({ file = "/s/named.jsonl", name = "main named", modified = 10, date = "2025-06-01" }),
            entry({
                file = "/s/first.jsonl",
                name = nil,
                first_message = "fix deploy bug",
                modified = 20,
                date = "2025-06-03",
                worktree = auth,
            }),
        }

        assert.are.same({}, summary(Layout.rows(items, { repo_name = "pi2.nvim", query = "2025-06-03" })))
        assert.are.same({}, summary(Layout.rows(items, { repo_name = "pi2.nvim", query = "2025-06" })))
        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-03  fix deploy bug",
        }, summary(Layout.rows(items, { repo_name = "pi2.nvim", query = "fix deploy bug" })))
        assert.are.same({
            "group:pi2.nvim",
            "2025-06-01  main named",
        }, summary(Layout.rows(items, { repo_name = "pi2.nvim", query = "main named" })))
    end)

    it("keeps flat order and filters by partition name or session label below the threshold", function()
        local items = {
            entry({ file = "/s/z.jsonl", name = "zeta", date = "2025-06-02", modified = 100 }),
            entry({ file = "/s/a.jsonl", name = "alpha", date = "2025-06-01", modified = 900 }),
        }
        local opts = { repo_name = "pi2.nvim" }
        local rows, count = Layout.rows(items, opts)
        assert.equals(1, count)
        assert.are.same({ "2025-06-02  zeta", "2025-06-01  alpha" }, summary(rows))
        for _, row in ipairs(rows) do
            assert.equals("session", row.kind)
        end

        rows, count = Layout.rows(items, vim.tbl_extend("force", opts, { query = "pi2.nvim" }))
        assert.equals(1, count)
        assert.are.same({ "2025-06-02  zeta", "2025-06-01  alpha" }, summary(rows))

        rows = Layout.rows(items, vim.tbl_extend("force", opts, { query = "alpha" }))
        assert.are.same({ "2025-06-01  alpha" }, summary(rows))
    end)

    it("keeps incoming order, partition expansion, and session-only filtering in flat threshold overrides", function()
        local auth = wt("fix-auth")
        local polish = wt("polish")
        local items = {
            entry({ file = "/s/m.jsonl", name = "main one", date = "2025-06-01", modified = 10 }),
            entry({ file = "/s/f1.jsonl", name = "first", date = "2025-06-02", modified = 20, worktree = auth }),
            entry({ file = "/s/f2.jsonl", name = "second", date = "2025-06-03", modified = 30, worktree = auth }),
            entry({ file = "/s/p.jsonl", name = "polish work", date = "2025-06-04", modified = 40, worktree = polish }),
        }
        local opts = { repo_name = "pi2.nvim", threshold = 10 }
        local rows, count = Layout.rows(items, opts)
        assert.equals(3, count)
        assert.are.same({
            "2025-06-01  main one",
            "2025-06-02  first",
            "2025-06-03  second",
            "2025-06-04  polish work",
        }, summary(rows))
        for _, row in ipairs(rows) do
            assert.equals("session", row.kind)
        end

        rows, count = Layout.rows(items, vim.tbl_extend("force", opts, { query = "fix-auth" }))
        assert.equals(3, count)
        assert.are.same({ "2025-06-02  first", "2025-06-03  second" }, summary(rows))
        for _, row in ipairs(rows) do
            assert.equals("session", row.kind)
        end

        rows = Layout.rows(items, vim.tbl_extend("force", opts, { query = "second" }))
        assert.are.same({ "2025-06-03  second" }, summary(rows))
    end)

    it("breaks ranked session ties deterministically by file path and group title", function()
        local auth = wt("fix-auth")
        local polish = wt("polish")
        local items = {
            entry({ file = "/s/b.jsonl", name = "deploy b", modified = 100, worktree = auth }),
            entry({ file = "/s/a.jsonl", name = "deploy a", modified = 100, worktree = auth }),
            entry({ file = "/s/d.jsonl", name = "deploy d", modified = 100, worktree = polish }),
            entry({ file = "/s/c.jsonl", name = "deploy c", modified = 100, worktree = polish }),
        }
        local opts = { repo_name = "pi2.nvim", query = "deploy" }
        local first = summary(Layout.rows(items, opts))
        assert.are.same({
            "group:󰙅 fix-auth",
            "2025-06-01  deploy a",
            "2025-06-01  deploy b",
            "group:󰙅 polish",
            "2025-06-01  deploy c",
            "2025-06-01  deploy d",
        }, first)
        assert.are.same(first, summary(Layout.rows(items, opts)))
    end)

    it("orders equally relevant group-name matches by title, then partition key", function()
        local items = {
            entry({
                file = "/s/y.jsonl",
                name = "y session",
                modified = 100,
                worktree = { name = "y-deploy", path = MAIN .. "/.worktrees/a-y" },
            }),
            entry({
                file = "/s/x.jsonl",
                name = "x session",
                modified = 100,
                worktree = { name = "x-deploy", path = MAIN .. "/.worktrees/z-x" },
            }),
        }
        local rows = Layout.rows(items, { repo_name = "pi2.nvim", query = "deploy" })
        assert.are.same({
            "group:󰙅 x-deploy",
            "2025-06-01  x session",
            "group:󰙅 y-deploy",
            "2025-06-01  y session",
        }, summary(rows))

        local dup_items = {
            entry({
                file = "/s/p2.jsonl",
                name = "p2",
                modified = 100,
                worktree = { name = "same", path = MAIN .. "/.worktrees/b-same" },
            }),
            entry({
                file = "/s/p1.jsonl",
                name = "p1",
                modified = 100,
                worktree = { name = "same", path = MAIN .. "/.worktrees/a-same" },
            }),
        }
        local dup_rows = Layout.rows(dup_items, { repo_name = "pi2.nvim", query = "same" })
        assert.are.same({
            "group:󰙅 same",
            "2025-06-01  p1",
            "group:󰙅 same",
            "2025-06-01  p2",
        }, summary(dup_rows))
        assert.equals(MAIN .. "/.worktrees/a-same", dup_rows[1].partition)
    end)
end)
