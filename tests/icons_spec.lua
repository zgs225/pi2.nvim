-- The glyph resolver behind @-mention completion (pi.icons).
--
-- Neither icon plugin is installed in the plenary environment, and the module
-- probes them at CALL time (`pcall(require, …)`) and caches per extension, so
-- this spec drives the real resolution order by injecting fake modules into
-- `package.loaded` and counting the probes.

local Icons = require("pi.icons")
local Config = require("pi.config")

describe("path icons", function()
    local orig_devicons = package.loaded["nvim-web-devicons"]
    local orig_mini = package.loaded["mini.icons"]

    --- Install `mod` as the loaded module `name` (nil = "not installed").
    ---@param name string
    ---@param mod table?
    local function stub(name, mod)
        package.loaded[name] = mod
    end

    after_each(function()
        stub("nvim-web-devicons", orig_devicons)
        stub("mini.icons", orig_mini)
        Icons._reset()
        Config.setup({})
    end)

    it("returns the directory glyph and its group for a directory", function()
        local glyph, hl = Icons.get("lua/pi/", "dir")

        assert.are.equal("PiPathIconDir", hl)
        assert.is_true(type(glyph) == "string" and #glyph > 0)
        -- Every directory entry gets the same glyph, extension or not.
        assert.are.equal(glyph, Icons.get("src", "dir"))
        assert.are_not.equal(glyph, Icons.get("lua/pi/init.lua", "file"))
    end)

    it("never asks a plugin for a directory", function()
        local calls = 0
        stub("nvim-web-devicons", {
            get_icon = function()
                calls = calls + 1
                return "X"
            end,
        })
        Icons._reset()

        Icons.get("a/", "dir")

        assert.are.equal(0, calls)
    end)

    it("falls back to the built-in table with no plugin installed", function()
        local glyph, hl = Icons.get("lua/pi/init.lua", "file")

        assert.are.equal("PiPathIcon", hl)
        assert.is_true(type(glyph) == "string" and #glyph > 0)
        -- An unknown extension and no extension at all both get the default.
        assert.are.equal(Icons.get("Makefile", "file"), Icons.get("a.unknown-ext", "file"))
        assert.are_not.equal(glyph, Icons.get("a.unknown-ext", "file"))
    end)

    it("lowercases the extension before looking it up", function()
        assert.are.equal(Icons.get("a.lua", "file"), Icons.get("A.LUA", "file"))
    end)

    it("treats a dotfile as having no extension", function()
        assert.are.equal(Icons.get("a.unknown-ext", "file"), Icons.get(".gitignore", "file"))
    end)

    it("always returns a string glyph", function()
        for _, path in ipairs({ "", "/", "a/", ".", "no/slash", "trailing/" }) do
            assert.is_true(type(Icons.get(path, "file")) == "string")
        end
    end)

    it("prefers nvim-web-devicons and keeps our own highlight group", function()
        stub("nvim-web-devicons", {
            get_icon = function(name, ext, opts)
                return "DEV:" .. name .. ":" .. ext .. ":" .. tostring(opts.default), "DevIconHl"
            end,
        })
        Icons._reset()

        local glyph, hl = Icons.get("lua/pi/init.lua", "file")

        assert.are.equal("DEV:init.lua:lua:false", glyph)
        assert.are.equal("PiPathIcon", hl)
    end)

    it("falls back to mini.icons when devicons has no answer", function()
        stub("nvim-web-devicons", {
            get_icon = function()
                return nil
            end,
        })
        stub("mini.icons", {
            get = function(kind, path)
                return "MINI:" .. kind .. ":" .. path, "MiniIconsGrey"
            end,
        })
        Icons._reset()

        assert.are.equal("MINI:file:a.py", Icons.get("a.py", "file"))
    end)

    it("falls back to the built-in table when both plugins decline", function()
        stub("nvim-web-devicons", {
            get_icon = function()
                return nil
            end,
        })
        stub("mini.icons", {
            get = function()
                return nil
            end,
        })
        Icons._reset()

        assert.are.equal("PiPathIcon", select(2, Icons.get("a.lua", "file")))
        assert.are.equal(Icons.get("a.unknown-ext", "file"), Icons.get("a.zzz", "file"))
    end)

    it("caches the resolved answer per extension", function()
        local calls = 0
        stub("nvim-web-devicons", {
            get_icon = function()
                calls = calls + 1
                return "D"
            end,
        })
        Icons._reset()

        assert.are.equal("D", Icons.get("a.lua", "file"))
        assert.are.equal("D", Icons.get("b.lua", "file"))
        assert.are.equal(1, calls)

        -- A different extension is a separate cache entry, so it probes again.
        Icons.get("c.py", "file")
        assert.are.equal(2, calls)
    end)

    it("keeps one cache entry per file name when there is no extension", function()
        -- devicons keys some icons on the bare name (`Makefile`, `.gitignore`),
        -- so two extensionless files must not share one cache entry.
        stub("nvim-web-devicons", {
            get_icon = function(name)
                return name == "Makefile" and "M" or "D"
            end,
        })
        Icons._reset()

        assert.are.equal("M", Icons.get("Makefile", "file"))
        assert.are.equal("D", Icons.get(".gitignore", "file"))
        -- ...and each one is still cached.
        assert.are.equal("M", Icons.get("Makefile", "file"))
    end)

    it("reads completion.icons at call time", function()
        Config.setup({})
        assert.is_true(Icons.enabled())

        Config.options.completion.icons = false
        assert.is_false(Icons.enabled())

        Config.setup({})
        assert.is_true(Icons.enabled())
    end)
end)
