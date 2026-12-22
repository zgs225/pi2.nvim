--- Popup item fields for both @-mention completion sources: the blink.cmp
--- source and the completefunc fallback. Pins the glyph + compact-path label,
--- the label detail, the full path used for insertion, the explicit blink
--- textEdit range, the directory-first score boost, the popup `kind` letters
--- (never "d" for a directory), and that providers/commands stay undecorated.

describe("completion popup items", function()
    local Config = require("pi.config")
    local FilesCache = require("pi.cache.files")
    local CommandsCache = require("pi.cache.commands")
    local Providers = require("pi.mention_providers")
    local Icons = require("pi.icons")
    local Matcher = require("pi.completion")
    local Blink = require("pi.completion.blink")
    local Omnifunc = require("pi.completion.omnifunc")

    local Kinds = vim.lsp.protocol.CompletionItemKind

    local orig_files = FilesCache.list
    local orig_commands = CommandsCache.list
    local orig_providers = Providers.list
    local orig_complete_files = Matcher.complete_files

    --- Install a fixed project file list for both sources.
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

    --- The glyph-plus-space prefix a popup label carries for path/kind.
    ---@param path string
    ---@param kind "file"|"dir"
    ---@return string
    local function glyph(path, kind)
        return Icons.get(path, kind) .. " "
    end

    --- blink.cmp items for a typed prompt line.
    ---@param line string
    ---@return table[] items
    local function blink(line)
        local result
        Blink.new():get_completions({ line = line, cursor = { 1, #line } }, function(res)
            result = res
        end)
        return result.items
    end

    --- The explicit textEdit the blink source must attach: from the trigger
    --- (`@` or `/`) to the cursor, which the helper above puts at line end.
    ---@param line string
    ---@param trigger string
    ---@param new_text string
    ---@return lsp.TextEdit
    local function text_edit_for(line, trigger, new_text)
        return {
            newText = new_text,
            range = {
                start = { line = 0, character = assert(line:find(trigger, 1, true)) - 1 },
                ["end"] = { line = 0, character = #line },
            },
        }
    end

    --- Every callback the real matcher makes for a prefix (path, kind,
    --- is_fuzzy and the presentation context it hands the source).
    ---@param prefix string
    ---@return { path: string, kind: "file"|"dir", is_fuzzy: boolean, ctx: pi.CompletionItemCtx }[]
    local function matcher_items(prefix)
        local items = {}
        Matcher.complete_files(prefix, function(path, kind, is_fuzzy, ctx)
            items[#items + 1] = { path = path, kind = kind, is_fuzzy = is_fuzzy, ctx = ctx }
            return {}
        end)
        return items
    end

    --- The rank score the real matcher assigns to one fuzzy hit. The number is
    --- read from `ctx.score` instead of hardcoded so ranking tweaks do not
    --- silently weaken the ordering assertions.
    ---@param prefix string
    ---@param path string
    ---@return integer score
    local function fuzzy_score(prefix, path)
        for _, item in ipairs(matcher_items(prefix)) do
            if item.is_fuzzy and item.path == path and item.ctx.score then
                return item.ctx.score
            end
        end
        error(("no fuzzy score for %q under prefix %q"):format(path, prefix))
    end

    --- Point the source at exactly these fuzzy hits, bypassing the matcher so
    --- out-of-range scores can be exercised (a real file list cannot produce
    --- them). `score` may be omitted, mimicking an older caller.
    ---@param hits { path: string, kind?: "file"|"dir", score?: integer }[]
    local function stub_fuzzy(hits)
        Matcher.complete_files = function(_, make_item)
            local items = {}
            for _, hit in ipairs(hits) do
                items[#items + 1] = make_item(hit.path, hit.kind or "file", true, {
                    dir_first = false,
                    label = hit.path,
                    detail = nil,
                    score = hit.score,
                })
            end
            return items
        end
    end

    --- The item that inserts `@<path>`.
    ---@param items table[]
    ---@param path string
    ---@return table item
    local function item_for(items, path)
        for _, item in ipairs(items) do
            if item.insertText == "@" .. path then
                return item
            end
        end
        error(("no item inserts %q"):format("@" .. path))
    end

    --- The fuzzy sortText the source must build: "1", a fixed-width
    --- (99999 - score) tail, then the full path.
    ---@param score integer
    ---@param path string
    ---@return string
    local function fuzzy_sort_text(score, path)
        return "1" .. string.format("%06d", 99999 - score) .. path
    end

    after_each(function()
        FilesCache.list = orig_files
        CommandsCache.list = orig_commands
        Providers.list = orig_providers
        Matcher.complete_files = orig_complete_files
        -- Config is read at call time (G20); reset the flipped knobs.
        Config.setup({})
    end)

    describe("blink source", function()
        it("renders the glyph, compact label and detail, and boosts directories", function()
            with_files({ "lua/init.lua", "lua/pi/init.lua" })
            assert.same({
                {
                    label = glyph("lua/pi/", "dir") .. "pi/",
                    kind = Kinds.Folder,
                    insertText = "@lua/pi/",
                    filterText = "@lua/pi/",
                    textEdit = text_edit_for("@lua/", "@", "@lua/pi/"),
                    sortText = "0lua/pi/",
                    score_offset = 100,
                    labelDetails = { description = "lua/" },
                },
                {
                    label = glyph("lua/init.lua", "file") .. "init.lua",
                    kind = Kinds.File,
                    insertText = "@lua/init.lua",
                    filterText = "@lua/init.lua",
                    textEdit = text_edit_for("@lua/", "@", "@lua/init.lua"),
                    sortText = "0lua/init.lua",
                    labelDetails = { description = "lua/" },
                },
            }, blink("@lua/"))
        end)

        it("keeps fuzzy hits last, with the full path and no detail", function()
            with_files({ "pi/sub/x.lua", "lua/pi/init.lua" })
            assert.same({
                {
                    label = glyph("pi/sub/", "dir") .. "sub/",
                    kind = Kinds.Folder,
                    insertText = "@pi/sub/",
                    filterText = "@pi/sub/",
                    textEdit = text_edit_for("@pi/", "@", "@pi/sub/"),
                    sortText = "0pi/sub/",
                    score_offset = 100,
                    labelDetails = { description = "pi/" },
                },
                {
                    label = glyph("lua/pi/init.lua", "file") .. "lua/pi/init.lua",
                    kind = Kinds.File,
                    insertText = "@lua/pi/init.lua",
                    filterText = "@lua/pi/init.lua",
                    textEdit = text_edit_for("@pi/", "@", "@lua/pi/init.lua"),
                    sortText = fuzzy_sort_text(fuzzy_score("pi/", "lua/pi/init.lua"), "lua/pi/init.lua"),
                    score_offset = -10,
                    labelDetails = { description = "" },
                },
            }, blink("@pi/"))
        end)

        it("keeps collection order and no boost without a trailing slash", function()
            with_files({ "luax.txt", "lua/pi/init.lua" })
            local items = blink("@lua")
            assert.are.equal(2, #items)
            assert.are.equal(glyph("luax.txt", "file") .. "luax.txt", items[1].label)
            assert.are.equal(Kinds.File, items[1].kind)
            assert.are.equal("0luax.txt", items[1].sortText)
            assert.same({ description = "" }, items[1].labelDetails)
            assert.is_nil(items[1].score_offset)
            assert.are.equal(glyph("lua/", "dir") .. "lua/", items[2].label)
            assert.are.equal(Kinds.Folder, items[2].kind)
            assert.is_nil(items[2].score_offset)
        end)

        it("drops the glyph and its space when completion.icons is off", function()
            with_files({ "lua/init.lua", "lua/pi/init.lua" })
            Config.setup({ completion = { icons = false } })
            local items = blink("@lua/")
            assert.are.equal("pi/", items[1].label)
            assert.same({ description = "lua/" }, items[1].labelDetails)
            assert.are.equal("init.lua", items[2].label)
            assert.are.equal("@lua/pi/", items[1].insertText)
        end)

        it("pins textEdit from the trigger to the cursor so a fuzzy query is replaced, not duplicated", function()
            with_files({ "cli-proxy-api/values.yaml" })
            -- The prefix ends in "/" and differs from the fuzzy hit before it;
            -- blink's keyword heuristic would leave it in place and insert the
            -- full path after it (`@cliprox/@cli-proxy-api/values.yaml`).
            local line = "从我的 @cliprox/"
            local item = item_for(blink(line), "cli-proxy-api/values.yaml")
            assert.same(text_edit_for(line, "@", "@cli-proxy-api/values.yaml"), item.textEdit)
            local range = item.textEdit.range
            local accepted = line:sub(1, range.start.character)
                .. item.textEdit.newText
                .. line:sub(range["end"].character + 1)
            assert.are.equal("从我的 @cli-proxy-api/values.yaml", accepted)
        end)

        it("uses the full path as label when compact_paths is off", function()
            with_files({ "lua/pi/init.lua" })
            Config.setup({ completion = { compact_paths = false } })
            assert.same({
                {
                    label = glyph("lua/pi/", "dir") .. "lua/pi/",
                    kind = Kinds.Folder,
                    insertText = "@lua/pi/",
                    filterText = "@lua/pi/",
                    textEdit = text_edit_for("@lua/", "@", "@lua/pi/"),
                    sortText = "0lua/pi/",
                    score_offset = 100,
                    labelDetails = { description = "" },
                },
            }, blink("@lua/"))
        end)

        it("renders the built-in /loop command as a Keyword item", function()
            with_commands({})
            assert.same({
                {
                    label = "/loop",
                    kind = Kinds.Keyword,
                    insertText = "/loop",
                    filterText = "/loop",
                    textEdit = text_edit_for("/loo", "/", "/loop"),
                    sortText = "0loop",
                    score_offset = 0,
                    labelDetails = { description = "Repeat a prompt on an interval, cron or self-paced schedule" },
                },
            }, blink("/loo"))
        end)

        it("renders every frontend-local command as a Keyword item with its description", function()
            with_commands({})
            local expected = {
                new = "Start a fresh conversation",
                tree = "Open the session tree navigator",
                fork = "Fork a new session from a past user message",
                clone = "Clone the current branch into a new session",
                loop = "Repeat a prompt on an interval, cron or self-paced schedule",
            }
            for name, description in pairs(expected) do
                local text = "/" .. name
                assert.same({
                    {
                        label = text,
                        kind = Kinds.Keyword,
                        insertText = text,
                        filterText = text,
                        textEdit = text_edit_for(text, "/", text),
                        sortText = "0" .. name,
                        score_offset = 0,
                        labelDetails = { description = description },
                    },
                }, blink(text))
            end
        end)
    end)

    describe("fuzzy item ordering", function()
        it("puts a fixed-width 6-digit score tail after the 1 prefix", function()
            with_files({ "pi/sub/x.lua", "lua/pi/init.lua" })
            local path = "lua/pi/init.lua"
            local item = item_for(blink("@pi/"), path)
            assert.are.equal("1", item.sortText:sub(1, 1))
            -- "1" + 6 digits = 7 bytes in front of the untouched full path.
            assert.are.equal(7, #item.sortText - #path)
            assert.are.equal(path, item.sortText:sub(8))
            assert.are.equal(-10, item.score_offset)
            assert.are.equal(Kinds.File, item.kind)
        end)

        it("gives the higher score the lexicographically smaller sortText", function()
            with_files({ "z/xinitx.lua", "a/init.lua" })
            local high = fuzzy_score("init", "a/init.lua")
            local low = fuzzy_score("init", "z/xinitx.lua")
            assert.is_true(high > low)
            local items = blink("@init")
            local high_item = item_for(items, "a/init.lua")
            local low_item = item_for(items, "z/xinitx.lua")
            assert.are.equal(fuzzy_sort_text(high, "a/init.lua"), high_item.sortText)
            assert.are.equal(fuzzy_sort_text(low, "z/xinitx.lua"), low_item.sortText)
            assert.is_true(high_item.sortText < low_item.sortText)
        end)

        it("clamps out-of-range scores into the 6-digit tail", function()
            with_files({})
            stub_fuzzy({ { path = "big.lua", score = 99999 }, { path = "neg.lua", score = -5 }, { path = "none.lua" } })
            local items = blink("@zz")
            -- score >= 99999 clamps to 99999 -> tail 000000, negative clamps to
            -- 0 -> tail 099999; a missing score behaves like 0.
            assert.are.equal("1" .. "000000" .. "big.lua", item_for(items, "big.lua").sortText)
            assert.are.equal("1" .. "099999" .. "neg.lua", item_for(items, "neg.lua").sortText)
            assert.are.equal("1" .. "099999" .. "none.lua", item_for(items, "none.lua").sortText)
        end)

        it("renders a fuzzy directory as a Folder item with the full path", function()
            with_files({ "lua/pi/ui/chat/init.lua" })
            local dir = "lua/pi/ui/chat/"
            local items = blink("@chat")
            local item = item_for(items, dir)
            assert.are.equal(Kinds.Folder, item.kind)
            assert.are.equal("@" .. dir, item.insertText)
            assert.are.equal("@" .. dir, item.filterText)
            assert.are.equal(-10, item.score_offset)
            assert.are.equal(glyph(dir, "dir") .. dir, item.label)
            assert.same({ description = "" }, item.labelDetails)
            assert.are.equal("1", item.sortText:sub(1, 1))
            assert.are.equal(7, #item.sortText - #dir)
            -- The sibling file hit stays a File item.
            assert.are.equal(Kinds.File, item_for(items, dir .. "init.lua").kind)
        end)

        it("leaves prefix items score-less with the 0-prefixed sortText", function()
            with_files({ "lua/init.lua", "lua/pi/init.lua" })
            local prefix_items = 0
            for _, item in ipairs(matcher_items("lua/")) do
                if not item.is_fuzzy then
                    prefix_items = prefix_items + 1
                    assert.is_nil(item.ctx.score)
                end
            end
            assert.is_true(prefix_items > 0)
            local dir = item_for(blink("@lua/"), "lua/pi/")
            assert.are.equal("0lua/pi/", dir.sortText)
            assert.are.equal(Kinds.Folder, dir.kind)
            assert.are.equal(100, dir.score_offset)
        end)
    end)

    describe("completefunc source", function()
        it("renders abbr/menu/kind while inserting the full @path", function()
            with_files({ "lua/init.lua", "lua/pi/init.lua" })
            assert.same({
                {
                    word = "@lua/pi/",
                    abbr = glyph("lua/pi/", "dir") .. "pi/",
                    menu = "[Pi] lua/",
                    kind = "m",
                },
                {
                    word = "@lua/init.lua",
                    abbr = glyph("lua/init.lua", "file") .. "init.lua",
                    menu = "[Pi] lua/",
                    kind = "f",
                },
            }, Omnifunc.completefunc(0, "@lua/"))
        end)

        it("keeps fuzzy hits last with the full path and a bare menu", function()
            with_files({ "pi/sub/x.lua", "lua/pi/init.lua" })
            assert.same({
                {
                    word = "@pi/sub/",
                    abbr = glyph("pi/sub/", "dir") .. "sub/",
                    menu = "[Pi] pi/",
                    kind = "m",
                },
                {
                    word = "@lua/pi/init.lua",
                    abbr = glyph("lua/pi/init.lua", "file") .. "lua/pi/init.lua",
                    menu = "[Pi]",
                    kind = "f",
                },
            }, Omnifunc.completefunc(0, "@pi/"))
        end)

        it("drops the glyph and its space when completion.icons is off", function()
            with_files({ "lua/init.lua", "lua/pi/init.lua" })
            Config.setup({ completion = { icons = false } })
            local items = Omnifunc.completefunc(0, "@lua/")
            assert.are.equal("pi/", items[1].abbr)
            assert.are.equal("[Pi] lua/", items[1].menu)
            assert.are.equal("init.lua", items[2].abbr)
            assert.are.equal("@lua/init.lua", items[2].word)
        end)

        it("uses the full path and a bare menu when compact_paths is off", function()
            with_files({ "lua/pi/init.lua" })
            Config.setup({ completion = { compact_paths = false } })
            assert.same({
                {
                    word = "@lua/pi/",
                    abbr = glyph("lua/pi/", "dir") .. "lua/pi/",
                    menu = "[Pi]",
                    kind = "m",
                },
            }, Omnifunc.completefunc(0, "@lua/"))
        end)

        it("returns the built-in /loop command for a prompt line of /loo", function()
            with_commands({})
            local orig_buf = vim.api.nvim_get_current_buf()
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_set_current_buf(buf)
            vim.bo[buf].filetype = "pi-chat-prompt"
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "/loo" })
            vim.api.nvim_win_set_cursor(0, { 1, 3 })
            local ok, items = pcall(function()
                assert.are.equal(0, Omnifunc.completefunc(1, ""))
                return Omnifunc.completefunc(0, "/loo")
            end)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            if vim.api.nvim_buf_is_valid(orig_buf) then
                vim.api.nvim_set_current_buf(orig_buf)
            end
            if not ok then
                error(items)
            end
            assert.same({
                {
                    word = "/loop",
                    kind = "c",
                    menu = "[Pi]",
                    info = "local: Repeat a prompt on an interval, cron or self-paced schedule",
                },
            }, items)
        end)

        it("returns every frontend-local command with local source metadata", function()
            with_commands({})
            local expected = {
                new = "Start a fresh conversation",
                tree = "Open the session tree navigator",
                fork = "Fork a new session from a past user message",
                clone = "Clone the current branch into a new session",
                loop = "Repeat a prompt on an interval, cron or self-paced schedule",
            }
            for name, description in pairs(expected) do
                local text = "/" .. name
                assert.same({
                    { word = text, kind = "c", menu = "[Pi]", info = "local: " .. description },
                }, Omnifunc.completefunc(0, text))
            end
        end)
    end)

    describe("sort text formatting", function()
        --- The score tail of a fuzzy item's sortText ("1" prefix stripped).
        ---@param item table
        ---@return string
        local function tail(item)
            return item.sortText:sub(2, 7)
        end

        it("keeps the score tail at exactly 6 zero-padded digits for every score", function()
            with_files({})
            stub_fuzzy({
                { path = "zero.lua", score = 0 },
                { path = "mid.lua", score = 73 },
                { path = "big.lua", score = 99999 },
                { path = "neg.lua", score = -5 },
                { path = "none.lua" },
            })
            local items = blink("@zz")
            for _, path in ipairs({ "zero.lua", "mid.lua", "big.lua", "neg.lua", "none.lua" }) do
                local item = item_for(items, path)
                assert.are.equal(6, #tail(item), ("tail width for %s"):format(path))
                assert.is_truthy(tail(item):match("^%d%d%d%d%d%d$"), ("digits only for %s"):format(path))
                -- wide enough to hold the whole 6-digit tail before the path
                assert.are.equal(7, #item.sortText - #path)
            end
            -- "1" + (99999 - score, 6 digits) + the untouched path.
            assert.are.equal("1099999zero.lua", item_for(items, "zero.lua").sortText)
            assert.are.equal("1099926mid.lua", item_for(items, "mid.lua").sortText)
            assert.are.equal("1000000big.lua", item_for(items, "big.lua").sortText)
            -- A negative raw score clamps to 0 and therefore ties with score 0;
            -- a missing score behaves the same way.
            assert.are.equal("1099999neg.lua", item_for(items, "neg.lua").sortText)
            assert.are.equal("1099999none.lua", item_for(items, "none.lua").sortText)
            -- Equal widths make lexicographic order equal numeric order: the
            -- higher score wins the comparison.
            assert.is_true(
                item_for(items, "big.lua").sortText < item_for(items, "mid.lua").sortText
                    and item_for(items, "mid.lua").sortText < item_for(items, "zero.lua").sortText
            )
        end)

        it("gives a fuzzy directory the tie-break sortText and no rank boost", function()
            with_files({ "lua/pi/ui/chat/init.lua" })
            local dir = "lua/pi/ui/chat/"
            local score = fuzzy_score("chat", dir)
            local item = item_for(blink("@chat"), dir)
            assert.are.equal(fuzzy_sort_text(score, dir), item.sortText)
            assert.are.equal(6, #item.sortText:sub(2, 7))
            -- Fuzzy items all carry the constant -10: it cannot lift a directory
            -- above a file. Only prefix items can get the positive dir_first
            -- boost, which is the one lever blink honours.
            assert.are.equal(-10, item.score_offset)
            assert.are.equal(Kinds.Folder, item.kind)
        end)

        it("never labels a directory as `d` (#define or macro) in the completefunc", function()
            with_files({ "lua/init.lua", "lua/pi/init.lua" })
            local items = Omnifunc.completefunc(0, "@lua/")
            local dir_item, file_item
            for _, item in ipairs(items) do
                -- :help complete-items: "d" is a #define or macro. Nothing in
                -- v/f/m/t/d means directory, so "d" must never come back.
                assert.is_true(item.kind ~= "d", ("kind 'd' for %q"):format(item.word))
                if item.word == "@lua/pi/" then
                    dir_item = item
                elseif item.word == "@lua/init.lua" then
                    file_item = item
                end
            end
            assert.is_not_nil(dir_item)
            assert.is_not_nil(file_item)
            assert.are.equal("m", dir_item.kind)
            assert.are.equal("f", file_item.kind)
            -- The presentation is untouched by the kind change.
            assert.are.equal(glyph("lua/pi/", "dir") .. "pi/", dir_item.abbr)
            assert.are.equal("[Pi] lua/", dir_item.menu)
        end)
    end)

    describe("untouched sources", function()
        it("leaves @mention provider items undecorated in both sources", function()
            with_files({})
            with_providers({ { name = "git-diff", description = "Show the diff" } })
            assert.same({
                {
                    label = "@git-diff",
                    kind = Kinds.Reference,
                    insertText = "@git-diff",
                    filterText = "@git-diff",
                    textEdit = text_edit_for("@git", "@", "@git-diff"),
                    sortText = "0git-diff",
                    score_offset = 0,
                    labelDetails = { description = "Show the diff" },
                },
            }, blink("@git"))
            assert.same(
                { { word = "@git-diff", kind = "v", menu = "[Pi]", info = "Show the diff" } },
                Omnifunc.completefunc(0, "@git")
            )
        end)

        it("leaves slash-command items undecorated", function()
            with_files({})
            with_commands({ { name = "help", description = "show help", source = "prompt" } })
            assert.same({
                {
                    label = "/help",
                    kind = Kinds.Snippet,
                    insertText = "/help",
                    filterText = "/help",
                    textEdit = text_edit_for("/he", "/", "/help"),
                    sortText = "0help",
                    score_offset = 0,
                    labelDetails = { description = "show help" },
                },
            }, blink("/he"))
        end)
    end)
end)
