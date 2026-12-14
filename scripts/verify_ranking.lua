-- Ranking verification for `@`-mention file completion (issue #136, S2).
--
--   nvim --headless -u NONE -l scripts/verify_ranking.lua [--root <dir>] [--impl <dir>]
--
-- `--root` selects the CORPUS: the checkout whose `git ls-files` is run
-- (default: the repo that contains this script), so the same assertions can be
-- pointed at a baseline checkout.
--
-- `--impl` selects only the `lua/` tree that is loaded (default: `--root`'s).
-- The two are separate on purpose: an A/B or mutation run needs the SAME corpus
-- with a DIFFERENT implementation, and a `git archive` copy (no `.git`) does not
-- list the same files at all — pointing `--root` at it changed both sides at
-- once and made the comparison meaningless. `--impl /tmp/mutant` keeps the
-- corpus here while loading the mutant's `complete_files`.
--
-- Every real-corpus assertion runs against that corpus (`git ls-files --cached
-- --others --exclude-standard`) with only `pi.cache.files` stubbed — the numbers
-- therefore come from the same file list the completion menu sees.
--
-- Four kinds of assertion:
--   1. external oracle — the top-4 lists and the `ui/chat` count published in
--      the issue for the prototype (S2-3), independent of our own spec;
--   2. global invariants (S2-2) — ranked block: no duplicate path, at most
--      MAX_FUZZY_RESULTS fuzzy items, non-increasing `ctx.score`, and every
--      emitted fuzzy candidate really satisfies `fuzzy_match`;
--   3. the pass-1-only lock (acceptance #5) — a trailing-slash query emits
--      nothing from the ranked pass, so `@lua/pi/` keeps its prefix order;
--   4. reviewer-measured regressions (section 7) — the two-tier window, the
--      exact-basename directory, duplicate corpus paths and one natural
--      abbreviation. Each runs on its own small corpus, so a regression names
--      itself instead of quietly rearranging a top-4 list.
--
-- Prints PASS/FAIL per assertion, a summary, and exits 1 on any failure.

local MAX_FUZZY_RESULTS = 100

local root = nil
local impl = nil
---@param argv string[]
local function parse_args(argv)
    local i = 1
    while i <= #argv do
        local a = argv[i]
        if a == "--root" then
            root = argv[i + 1]
            if not root or root == "" then
                print("usage: nvim --headless -u NONE -l scripts/verify_ranking.lua [--root <dir>] [--impl <dir>]")
                vim.cmd("cq 2")
            end
            i = i + 2
        elseif a:sub(1, 7) == "--root=" then
            root = a:sub(8)
            i = i + 1
        elseif a == "--impl" then
            impl = argv[i + 1]
            if not impl or impl == "" then
                print("usage: nvim --headless -u NONE -l scripts/verify_ranking.lua [--root <dir>] [--impl <dir>]")
                vim.cmd("cq 2")
            end
            i = i + 2
        elseif a:sub(1, 7) == "--impl=" then
            impl = a:sub(8)
            i = i + 1
        else
            i = i + 1
        end
    end
end

parse_args(arg or {})

local script = debug.getinfo(1, "S").source:gsub("^@", "")
local default_root = vim.fn.fnamemodify(script, ":p:h:h")
root = vim.fn.fnamemodify(root or default_root, ":p")
root = root:gsub("/+$", "")
-- Only the `lua/` tree moves; the corpus above stays put (see the header).
impl = vim.fn.fnamemodify(impl or root, ":p")
impl = impl:gsub("/+$", "")

package.path = impl .. "/lua/?.lua;" .. impl .. "/lua/?/init.lua;" .. package.path

--- Files handed to `complete_files` by the stubbed cache.
---@type string[]
local current_files = {}

package.loaded["pi.cache.files"] = {
    ---@param _cwd string?
    ---@return string[]
    list = function(_cwd)
        return current_files
    end,
    is_pi_prompt_buf = function()
        return true
    end,
}

local completion = require("pi.completion")

---@param path string
---@param kind "file"|"dir"
---@param is_fuzzy boolean
---@param ctx pi.CompletionItemCtx
---@return { path: string, kind: "file"|"dir", fuzzy: boolean, ctx: pi.CompletionItemCtx }
local function make_item(path, kind, is_fuzzy, ctx)
    return { path = path, kind = kind, fuzzy = is_fuzzy, ctx = ctx }
end

---@class pi.VerifyItem
---@field path string
---@field kind "file"|"dir"
---@field fuzzy boolean
---@field ctx pi.CompletionItemCtx

---@type pi.VerifyItem[]
local items = {}

--- Complete `q` against the loaded corpus and make its items the current ones.
---@param q string
---@return pi.VerifyItem[]
local function run(q)
    items = completion.complete_files(q, make_item)
    return items
end

---@type integer
local checks = 0
---@type string[]
local failures = {}

---@param name string
---@param ok boolean
---@param detail string?
local function check(name, ok, detail)
    checks = checks + 1
    print(string.format("[%s] %s%s", ok and "PASS" or "FAIL", name, detail and (" — " .. detail) or ""))
    if not ok then
        failures[#failures + 1] = name
    end
end

---@param list string[]
---@return string
local function joined(list)
    return "{" .. table.concat(list, ", ") .. "}"
end

--- Detail string for a check: nil when it passed, so a PASS line stays clean
--- (Lua's `ok and nil or x` idiom never yields nil — it always yields `x`).
---@param ok boolean
---@param when_failed string
---@return string?
local function failure_detail(ok, when_failed)
    if ok then
        return nil
    end
    return when_failed
end

--- First non-monotonic step of a run's fuzzy block, or nil when every fuzzy item
--- carries a numeric `ctx.score` and the block never steps up (the window
--- contract: the ranked tail is emitted best-first).
---@param list pi.VerifyItem[]
---@return string?
local function non_increasing_violation(list)
    local last_score = nil
    for _, item in ipairs(list) do
        if item.fuzzy then
            local score = item.ctx and item.ctx.score
            if type(score) ~= "number" then
                return string.format("`%s` has no numeric ctx.score", item.path)
            end
            if last_score and score > last_score then
                return string.format("`%s` scored %d after %d", item.path, score, last_score)
            end
            last_score = score
        end
    end
    return nil
end

---@param list pi.VerifyItem[]
---@param count integer
---@return string[]
local function head_paths(list, count)
    local out = {}
    for i = 1, math.min(count, #list) do
        out[i] = list[i].path
    end
    return out
end

--- Independent (naive) implementation of `complete_files`' PASS 1: prefix
--- matches with directory collapsing, directories first for a trailing-slash
--- query. Acceptance #5 is "`@lua/pi/` output unchanged", so the lock is
--- byte-identical output of this reference, not a fuzzy-item count.
---@param files string[]
---@param prefix string
---@return string[] paths in the order pass 1 must emit
local function reference_pass1(files, prefix)
    local paths = {}
    local is_dir = {}
    local seen_dirs = {}
    local plen = #prefix
    local first_byte = plen > 0 and prefix:byte(1) or nil
    for _, path in ipairs(files) do
        if plen == 0 or (path:byte(1) == first_byte and path:sub(1, plen) == prefix) then
            local slash = path:find("/", plen + 1)
            if slash then
                local dir = path:sub(1, slash)
                if not seen_dirs[dir] then
                    seen_dirs[dir] = true
                    paths[#paths + 1] = dir
                    is_dir[#is_dir + 1] = true
                end
            else
                paths[#paths + 1] = path
                is_dir[#is_dir + 1] = false
            end
        end
    end

    local completion_opts = require("pi.config").options.completion or {}
    local dir_first = prefix:sub(-1) == "/" and completion_opts.dir_first ~= false
    local out = {}
    if dir_first then
        for i = 1, #paths do
            if is_dir[i] then
                out[#out + 1] = paths[i]
            end
        end
        for i = 1, #paths do
            if not is_dir[i] then
                out[#out + 1] = paths[i]
            end
        end
    else
        out = paths
    end
    return out
end

---@param actual string[]
---@param expected string[]
---@return boolean
local function same_list(actual, expected)
    if #actual ~= #expected then
        return false
    end
    for i = 1, #actual do
        if actual[i] ~= expected[i] then
            return false
        end
    end
    return true
end

--- Top-N list of `q`, compared against the oracle from the issue.
---@param q string
---@param n integer
---@param expected string[]
local function check_top(q, n, expected)
    local got = head_paths(run(q), n)
    local ok = same_list(got, expected)
    check(string.format("`%s` top-%d == oracle", q, n), ok, failure_detail(ok, "got " .. joined(got)))
end

--- Project file list of a checkout (same source as `pi.cache.files`).
---@param dir string
---@return string[]
local function real_corpus(dir)
    local listed = vim.fn.systemlist({ "git", "-C", dir, "ls-files", "--cached", "--others", "--exclude-standard" })
    if vim.v.shell_error == 0 and #listed > 0 then
        return listed
    end
    local files = {}
    ---@param abs string
    ---@param prefix string
    local function walk(abs, prefix)
        local entries = {}
        local handle = vim.loop.fs_scandir(abs)
        if not handle then
            return
        end
        while true do
            local name, kind = vim.loop.fs_scandir_next(handle)
            if not name then
                break
            end
            if name ~= ".git" then
                entries[#entries + 1] = { name = name, kind = kind }
            end
        end
        table.sort(entries, function(a, b)
            return a.name < b.name
        end)
        for _, entry in ipairs(entries) do
            local rel = prefix == "" and entry.name or (prefix .. "/" .. entry.name)
            local child = abs .. "/" .. entry.name
            local kind = entry.kind
            if kind ~= "file" and kind ~= "directory" then
                local stat = vim.loop.fs_stat(child)
                kind = stat and stat.type or nil
            end
            if kind == "directory" then
                walk(child, rel)
            elseif kind == "file" then
                files[#files + 1] = rel
            end
        end
    end
    walk(dir, "")
    return files
end

local corpus = real_corpus(root)
current_files = corpus
print("verify_ranking: @-mention file completion ranking")
print("root:    " .. root .. " (corpus)")
print("impl:    " .. impl .. " (lua/)")
print("module:  " .. debug.getinfo(completion.complete_files, "S").source:gsub("^@", ""))
print(string.format("corpus:  %d files", #corpus))
print("")

-- 1. Oracle: `init` — the query from the issue's acceptance screenshot.
check_top("init", 4, {
    "lua/pi/init.lua",
    "lua/pi/ask/init.lua",
    "lua/pi/todo/init.lua",
    "lua/pi/ui/chat/init.lua",
})

-- 2. Oracle: `cfg` — a mid-word (non-boundary) match must still beat nothing.
check_top("cfg", 4, {
    "lua/pi/config.lua",
    "doc/configuration.md",
    "tests/config_contract_spec.lua",
    "tests/config_defaults_spec.lua",
})

-- 3. Oracle: `ui/chat` — a navigation query. The issue's oracle says 17 items,
-- all inside a `lua/pi/ui/chat/` tree. On this corpus the tree exists TWICE:
-- the plugin's own `lua/pi/ui/chat/` (12 files) and the checks' fixtures
-- `scripts/checks/fixtures/*/lua/pi/ui/chat/` (5 more). 12 + 5 = 17, so the
-- count is the oracle's; "strictly under `lua/pi/ui/chat/`" is not literally
-- true for the fixture copies, and the assertion is split accordingly:
--   * count == 17 (the oracle number),
--   * every item's path ends in a `lua/pi/ui/chat/` segment (no off-tree hit),
--   * exactly the 12 plugin files are strictly under `lua/pi/ui/chat/`.
do
    run("ui/chat")
    local off_tree = {}
    local strict = {}
    for _, item in ipairs(items) do
        if not item.path:find("lua/pi/ui/chat/", 1, true) then
            off_tree[#off_tree + 1] = item.path
        end
        if item.path:sub(1, #"lua/pi/ui/chat/") == "lua/pi/ui/chat/" then
            strict[#strict + 1] = item.path
        end
    end
    local expected_strict = {}
    for _, path in ipairs(corpus) do
        if path:sub(1, #"lua/pi/ui/chat/") == "lua/pi/ui/chat/" then
            expected_strict[#expected_strict + 1] = path
        end
    end
    table.sort(expected_strict)
    table.sort(strict)
    check("`ui/chat` yields 17 items", #items == 17, string.format("got %d", #items))
    check("`ui/chat` items all live in a `lua/pi/ui/chat/` tree", #off_tree == 0, joined(off_tree))
    check(
        string.format("`ui/chat` covers exactly the %d plugin files", #expected_strict),
        same_list(strict, expected_strict),
        failure_detail(same_list(strict, expected_strict), "got " .. joined(strict))
    )
    print(
        string.format(
            "       note: %d items, %d strictly under lua/pi/ui/chat/, %d under scripts/checks/fixtures/*/lua/pi/ui/chat/",
            #items,
            #strict,
            #items - #strict
        )
    )
end

-- 4. Oracle: `chat` — a bare name must offer the DIRECTORY first, so opening it
-- navigates instead of jumping to one of its files.
do
    local first = run("chat")[1]
    check(
        "`chat` first item is the directory `lua/pi/ui/chat/` (kind dir)",
        first ~= nil and first.path == "lua/pi/ui/chat/" and first.kind == "dir",
        first and string.format("got %s (%s)", first.path, first.kind) or "no items"
    )
end

-- 5. Global invariants over a broad query set (S2-2).
local GLOBAL_QUERIES = {
    "init",
    "cfg",
    "chat",
    "ui",
    "pi",
    "lua",
    "doc",
    "test",
    "spec",
    "config",
    "main",
    "completion",
    "ui/chat",
    "lua/pi/",
}

for _, q in ipairs(GLOBAL_QUERIES) do
    local list = run(q)
    local seen = {}
    local dupes = {}
    local fuzzy = 0
    local unmatched = {}
    for _, item in ipairs(list) do
        if seen[item.path] then
            dupes[#dupes + 1] = item.path
        end
        seen[item.path] = true
        if item.fuzzy then
            fuzzy = fuzzy + 1
            if not completion.fuzzy_match(q, item.path) then
                unmatched[#unmatched + 1] = item.path
            end
        end
    end
    local non_monotonic = non_increasing_violation(list)

    check(string.format("`%s`: no duplicate emitted path", q), #dupes == 0, joined(dupes))
    check(
        string.format("`%s`: at most %d fuzzy items", q, MAX_FUZZY_RESULTS),
        fuzzy <= MAX_FUZZY_RESULTS,
        string.format("got %d", fuzzy)
    )
    check(string.format("`%s`: fuzzy ctx.score non-increasing", q), non_monotonic == nil, non_monotonic)
    check(string.format("`%s`: every fuzzy item satisfies fuzzy_match", q), #unmatched == 0, joined(unmatched))
    if q:sub(-1) == "/" then
        -- A navigation query: pass 1 owns every path under the typed prefix, so
        -- the ranked pass must not add one there (it may still offer fuzzy
        -- hits from elsewhere in a corpus that nests the same prefix).
        local under_prefix = {}
        for _, item in ipairs(list) do
            if item.fuzzy and item.path:sub(1, #q) == q then
                under_prefix[#under_prefix + 1] = item.path
            end
        end
        check(
            string.format("`%s`: trailing slash adds no fuzzy item under the prefix", q),
            #under_prefix == 0,
            joined(under_prefix)
        )
    end
end

-- 6. Acceptance #5 regression lock: `lua/pi/` is pure navigation — pass 1 owns
-- every path under the prefix, in the directory-first order the previous
-- implementation produced.
--
-- NOTE (measured, not assumed): the corpus also contains nested copies of the
-- prefix — `scripts/checks/fixtures/*/lua/pi/**` — which no prefix rule can
-- cover, so the ranked pass still offers them as fuzzy hits (29 of them). That
-- is not a regression: the 888b9a7 baseline emits the SAME 29 paths for
-- `lua/pi/` (51 prefix + 29 fuzzy, identical split). The invariant that actually
-- has teeth is therefore (a) the 51 prefix items are byte-identical to the
-- reference pass 1, (b) no fuzzy item is emitted under `lua/pi/` itself, and
-- (c) every candidate the corpus offers outside the prefix — and only those —
-- reaches the ranked block.
do
    local list = run("lua/pi/")
    local emitted_prefix = {}
    local fuzzy = {}
    for _, item in ipairs(list) do
        if item.fuzzy then
            fuzzy[#fuzzy + 1] = item.path
        else
            emitted_prefix[#emitted_prefix + 1] = item.path
        end
    end

    local expected = reference_pass1(corpus, "lua/pi/")
    local same = same_list(emitted_prefix, expected)
    local pass1_detail = nil
    if not same then
        for i = 1, math.max(#emitted_prefix, #expected) do
            if emitted_prefix[i] ~= expected[i] then
                pass1_detail = string.format(
                    "index %d: emitted %s, expected %s",
                    i,
                    tostring(emitted_prefix[i]),
                    tostring(expected[i])
                )
                break
            end
        end
    end
    check("`lua/pi/`: prefix items are exactly pass-1 order (directory-first)", same, pass1_detail)

    local under_prefix = {}
    for _, path in ipairs(fuzzy) do
        if path:sub(1, #"lua/pi/") == "lua/pi/" then
            under_prefix[#under_prefix + 1] = path
        end
    end
    check("`lua/pi/`: pass 1 alone covers `lua/pi/` (no fuzzy item under it)", #under_prefix == 0, joined(under_prefix))

    -- Every file outside the prefix that really is a subsequence match must be
    -- offered (the window is not exhausted here): nothing is silently dropped.
    local expected_fuzzy = {}
    for _, path in ipairs(corpus) do
        if path:sub(1, #"lua/pi/") ~= "lua/pi/" and completion.fuzzy_match("lua/pi/", path) then
            expected_fuzzy[#expected_fuzzy + 1] = path
        end
    end
    local emitted_set = {}
    for _, path in ipairs(fuzzy) do
        emitted_set[path] = true
    end
    local missing = {}
    for _, path in ipairs(expected_fuzzy) do
        if not emitted_set[path] then
            missing[#missing + 1] = path
        end
    end
    local extra = {}
    for _, path in ipairs(fuzzy) do
        if path:sub(1, #"lua/pi/") == "lua/pi/" or not completion.fuzzy_match("lua/pi/", path) then
            extra[#extra + 1] = path
        end
    end
    local candidates_ok = #missing == 0 and #extra == 0
    check(
        string.format("`lua/pi/`: all %d nested-copy candidates are offered", #expected_fuzzy),
        candidates_ok,
        failure_detail(candidates_ok, "missing " .. joined(missing) .. " extra " .. joined(extra))
    )
    print(
        string.format(
            "       note: %d prefix items + %d fuzzy items from nested copies (`scripts/checks/fixtures/*/lua/pi/**`); "
                .. 'the 888b9a7 baseline emits the same split, so "zero fuzzy items" is not an invariant of this corpus',
            #emitted_prefix,
            #fuzzy
        )
    )
end

-- 7. Reviewer-measured regressions that no top-4 oracle above can see: the
-- two-tier window, the exact-basename directory exemption, duplicate corpus
-- paths, and one natural abbreviation. Each runs on its own corpus (restored
-- afterwards), so a regression names itself instead of quietly rearranging a
-- list that another assertion already covers.
do
    --- Run `fn` against `files`, then put the real corpus back.
    ---@param files string[]
    ---@param fn fun()
    local function with_corpus(files, fn)
        current_files = files
        fn()
        current_files = corpus
    end

    ---@param list pi.VerifyItem[]
    ---@param path string
    ---@return pi.VerifyItem?
    local function find_item(list, path)
        for _, item in ipairs(list) do
            if item.path == path then
                return item
            end
        end
        return nil
    end

    --- Every path of a run, in emitted order.
    ---@param list pi.VerifyItem[]
    ---@return string[]
    local function all_paths(list)
        return head_paths(list, #list)
    end

    -- 7a. Tier B always competes. 120 basenames match `abc` only through wide
    -- gaps — 16 + (16-11) + (16-7) + NAME_BONUS 24 = 70 — and fill the whole
    -- 100-item window; `a/b/c/zzz.lua` is a WHOLE-PATH hit whose basename
    -- (`zzz.lua`) does not match at all — 16 + 8*2 + (16+8-3) + (16+8-3) = 74 —
    -- and must survive them. The 121-path corpus from the issue does NOT
    -- discriminate: there the whole-path hit scores BELOW the basename hits, so
    -- a Tier-A-only window keeps it by accident.
    local wide = {}
    for i = 1, 120 do
        wide[i] = string.format("n/axxxxxxxxxbxxxxxc_%03d.lua", i)
    end
    wide[#wide + 1] = "a/b/c/zzz.lua"
    with_corpus(wide, function()
        local list = run("abc")
        local present = find_item(list, "a/b/c/zzz.lua") ~= nil
        local ok = present and #list == MAX_FUZZY_RESULTS
        check(
            "`abc`: a whole-path hit (74) survives 120 basename hits (70) in one window",
            ok,
            failure_detail(ok, string.format("whole-path hit present=%s, %d items", tostring(present), #list))
        )
        local violation = non_increasing_violation(list)
        check("`abc`: fuzzy ctx.score non-increasing", violation == nil, violation)
    end)

    -- 7b. A directory whose OWN basename is exactly the typed text stays
    -- reachable even though pass 1 collapsed it into its ancestor: `x` shows
    -- `xylophone/` from pass 1, and `xylophone/src/x/` must come from the ranked
    -- pass. The ancestor-block rule used to swallow it.
    with_corpus({ "xylophone/a.lua", "xylophone/src/x/file.lua" }, function()
        local list = run("x")
        local dir = find_item(list, "xylophone/src/x/")
        local ok = dir ~= nil and dir.kind == "dir"
        check(
            "`x` offers the directory whose own basename is `x`",
            ok,
            failure_detail(ok, "got " .. joined(all_paths(list)))
        )
    end)

    -- 7c. A corpus that repeats a path must still emit it once: pass 1 collapses
    -- directories through `seen_dirs` and files through `seen_files`, so three
    -- copies of `lua/a/x.lua` next to `lua/a/y.lua` are exactly two items.
    with_corpus({ "lua/a/x.lua", "lua/a/x.lua", "lua/a/x.lua", "lua/a/y.lua" }, function()
        local list = run("lua/a/")
        local paths = all_paths(list)
        local ok = #paths == 2 and paths[1] == "lua/a/x.lua" and paths[2] == "lua/a/y.lua"
        check(
            "`lua/a/` emits 2 items for a corpus holding one path 3 times",
            ok,
            failure_detail(ok, "got " .. joined(paths))
        )
    end)

    -- 7d. A natural abbreviation on the REAL corpus. `compini` scored
    -- `lua/pi/completion/init.lua` 137 before the two-pass scan and 147 after;
    -- the assertion pins presence plus the GAIN (>= 147), never the exact rank —
    -- the neighbours' scores move whenever the corpus grows a file.
    local abbreviation = run("compini")
    local target = find_item(abbreviation, "lua/pi/completion/init.lua")
    local target_score = target and target.ctx and target.ctx.score
    local abbreviation_ok = target ~= nil and type(target_score) == "number" and target_score >= 147
    check(
        "`compini` offers lua/pi/completion/init.lua with ctx.score >= 147",
        abbreviation_ok,
        failure_detail(abbreviation_ok, string.format("score %s in %d items", tostring(target_score), #abbreviation))
    )
end

print("")
if #failures > 0 then
    print(string.format("SUMMARY: %d checks, %d FAILED — %s", checks, #failures, table.concat(failures, ", ")))
    vim.cmd("cq 1")
end

print(string.format("SUMMARY: %d checks, all PASS", checks))
vim.cmd("cq 0")
