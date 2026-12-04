--- Popup item fields for both @-mention completion sources: the blink.cmp
--- source and the completefunc fallback. Pins the glyph + compact-path label,
--- the label detail, the full path used for insertion, the directory-first
--- score boost, and that providers/commands stay undecorated.

describe("completion popup items", function()
    local Config = require("pi.config")
    local FilesCache = require("pi.cache.files")
    local CommandsCache = require("pi.cache.commands")
    local Providers = require("pi.mention_providers")
    local Icons = require("pi.icons")
    local Blink = require("pi.completion.blink")
    local Omnifunc = require("pi.completion.omnifunc")

    local Kinds = vim.lsp.protocol.CompletionItemKind

    local orig_files = FilesCache.list
    local orig_commands = CommandsCache.list
    local orig_providers = Providers.list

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

    after_each(function()
        FilesCache.list = orig_files
        CommandsCache.list = orig_commands
        Providers.list = orig_providers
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
                    sortText = "0lua/pi/",
                    score_offset = 100,
                    labelDetails = { description = "lua/" },
                },
                {
                    label = glyph("lua/init.lua", "file") .. "init.lua",
                    kind = Kinds.File,
                    insertText = "@lua/init.lua",
                    filterText = "@lua/init.lua",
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
                    sortText = "0pi/sub/",
                    score_offset = 100,
                    labelDetails = { description = "pi/" },
                },
                {
                    label = glyph("lua/pi/init.lua", "file") .. "lua/pi/init.lua",
                    kind = Kinds.File,
                    insertText = "@lua/pi/init.lua",
                    filterText = "@lua/pi/init.lua",
                    sortText = "1lua/pi/init.lua",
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

        it("uses the full path as label when compact_paths is off", function()
            with_files({ "lua/pi/init.lua" })
            Config.setup({ completion = { compact_paths = false } })
            assert.same({
                {
                    label = glyph("lua/pi/", "dir") .. "lua/pi/",
                    kind = Kinds.Folder,
                    insertText = "@lua/pi/",
                    filterText = "@lua/pi/",
                    sortText = "0lua/pi/",
                    score_offset = 100,
                    labelDetails = { description = "" },
                },
            }, blink("@lua/"))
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
                    kind = "d",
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
                    kind = "d",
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
                    kind = "d",
                },
            }, Omnifunc.completefunc(0, "@lua/"))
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
                    sortText = "0help",
                    score_offset = 0,
                    labelDetails = { description = "show help" },
                },
            }, blink("/he"))
        end)
    end)
end)
