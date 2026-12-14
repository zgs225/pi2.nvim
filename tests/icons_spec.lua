-- The glyph resolver behind @-mention completion (pi.icons).
--
-- Neither icon plugin is installed in the plenary environment, and the module
-- probes them at CALL time (`pcall(require, …)`) and caches per file name +
-- extension — a fallback included, but only for the probe signature it was
-- resolved under — so this spec drives the real resolution order by injecting
-- fake modules into `package.loaded` and counting the probes (both the plugin
-- calls and the `require`s themselves).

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

    --- Number of `require` calls `fn` makes. `pi.icons` resolves `require` as a
    --- global at call time, so this is the exact probe the cache exists to
    --- avoid: `require` walks `package.path` for a module that is not there.
    ---@param fn function
    ---@return integer count
    local function count_requires(fn)
        local orig = _G.require
        local count = 0
        _G.require = function(name)
            count = count + 1
            return orig(name)
        end
        local ok, err = pcall(fn)
        _G.require = orig
        assert.is_true(ok, tostring(err))
        return count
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
            local glyph, hl = Icons.get(path, "file")
            assert.is_true(type(glyph) == "string")
            assert.are.equal("PiPathIcon", hl)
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

    it("caches the resolved answer per file name and extension", function()
        local calls = 0
        stub("nvim-web-devicons", {
            get_icon = function(name)
                calls = calls + 1
                return "D:" .. name
            end,
        })
        Icons._reset()

        -- A repeat lookup for the SAME path is a cache hit: no probe, no call.
        assert.are.equal("D:a.lua", Icons.get("a.lua", "file"))
        assert.are.equal("D:a.lua", Icons.get("a.lua", "file"))
        assert.are.equal(1, calls)

        -- The name is part of the answer (devicons prefers it), so a different
        -- basename is a separate cache entry and probes exactly once; a
        -- different extension is separate on top of that.
        assert.are.equal("D:b.lua", Icons.get("b.lua", "file"))
        assert.are.equal("D:c.py", Icons.get("c.py", "file"))
        assert.are.equal(3, calls)

        -- The directory part is NOT part of the answer: same name, cached.
        assert.are.equal("D:a.lua", Icons.get("src/nested/a.lua", "file"))
        assert.are.equal(3, calls)
    end)

    it("caches the fallback when no plugin is available", function()
        stub("nvim-web-devicons", nil)
        stub("mini.icons", nil)
        Icons._reset()

        -- The provider probe runs ONCE (for both plugins), on the first key...
        local first, first_probes
        first_probes = count_requires(function()
            first = Icons.get("a.unknown-ext", "file")
        end)
        assert.are.equal(2, first_probes)
        assert.is_true(type(first) == "string" and #first > 0)

        -- ...and never again for another key with the same signature: the probe
        -- is per SIGNATURE, not per key. Old per-key probing paid 2 here (and 2
        -- on the repeats, hence the whole "do not cache the negative" cost).
        local misses = count_requires(function()
            Icons.get("b.unknown-ext", "file")
            Icons.get("c.unknown-ext", "file")
        end)
        assert.are.equal(0, misses)

        -- Hits probe nothing either: the fallback is cached while the signature
        -- holds.
        local hits = {}
        local hit_probes = count_requires(function()
            hits[1] = Icons.get("a.unknown-ext", "file")
            hits[2] = Icons.get("a.unknown-ext", "file")
            hits[3] = Icons.get("b.unknown-ext", "file")
        end)

        assert.are.equal(0, hit_probes)
        assert.are.equal(first, hits[1])
        assert.are.equal(first, hits[2])
        assert.are.equal(hits[1], hits[3])
    end)

    it("re-probes the provider once per signature, not once per key", function()
        stub("nvim-web-devicons", nil)
        stub("mini.icons", nil)
        Icons._reset()
        Icons.get("a.unknown-ext", "file")

        -- A plugin appears: the signature changes, so exactly one re-probe
        -- happens and the keys resolved after it reuse the cached provider.
        stub("mini.icons", {
            get = function(_, path)
                return "M:" .. path
            end,
        })
        local glyphs = {}
        local probes = count_requires(function()
            glyphs[1] = Icons.get("a.unknown-ext", "file")
            glyphs[2] = Icons.get("b.unknown-ext", "file")
            glyphs[3] = Icons.get("c.unknown-ext", "file")
        end)

        assert.are.equal(2, probes)
        assert.are.equal("M:a.unknown-ext", glyphs[1])
        assert.are.equal("M:b.unknown-ext", glyphs[2])
        assert.are.equal("M:c.unknown-ext", glyphs[3])

        -- ``Icons.refresh()`` drops the provider too, so the probe runs again.
        Icons.refresh()
        local after_refresh = count_requires(function()
            Icons.get("b.unknown-ext", "file")
        end)
        assert.are.equal(2, after_refresh)
    end)

    it("never lets one file name poison another with the same extension", function()
        -- devicons prefers the file NAME over the extension, so `package.json`
        -- and `a.json` are different icons and must not share one entry.
        local by_name = { ["package.json"] = "PKG", ["a.json"] = "JSON" }
        stub("nvim-web-devicons", {
            get_icon = function(name)
                return by_name[name] or "DEF"
            end,
        })
        Icons._reset()

        assert.are.equal("PKG", Icons.get("proj/package.json", "file"))
        assert.are.equal("JSON", Icons.get("proj/a.json", "file"))

        -- ...and the other way round: no name's answer wins for another name.
        Icons.refresh()
        assert.are.equal("JSON", Icons.get("proj/a.json", "file"))
        assert.are.equal("PKG", Icons.get("proj/package.json", "file"))
    end)

    it("re-resolves once an icon plugin becomes available", function()
        -- First lookup with no plugin at all: the built-in fallback is cached,
        -- but only for the probe signature "nothing loaded", so a lazy plugin
        -- manager that loads mini.icons later is picked up on the NEXT call.
        stub("nvim-web-devicons", nil)
        stub("mini.icons", nil)
        Icons._reset()

        local fallback = Icons.get("a.unknown-ext", "file")
        assert.is_true(type(fallback) == "string" and #fallback > 0)
        assert.are.equal(fallback, Icons.get("b.unknown-ext", "file"))

        stub("mini.icons", {
            get = function(_, path)
                return "LATE:" .. path
            end,
        })

        -- The signature changed, so the cached fallback is ignored.
        assert.are.equal("LATE:a.unknown-ext", Icons.get("a.unknown-ext", "file"))
        -- ...and while it holds, the plugin answer is cached per key as usual.
        assert.are.equal("LATE:b.unknown-ext", Icons.get("b.unknown-ext", "file"))
        assert.are.equal("LATE:a.unknown-ext", Icons.get("a.unknown-ext", "file"))
    end)

    it("forgets cached answers on M.refresh()", function()
        stub("nvim-web-devicons", {
            get_icon = function()
                return "OLD"
            end,
        })
        Icons._reset()
        assert.are.equal("OLD", Icons.get("a.lua", "file"))

        stub("nvim-web-devicons", {
            get_icon = function()
                return "NEW"
            end,
        })
        assert.are.equal("OLD", Icons.get("a.lua", "file"))

        Icons.refresh()

        assert.are.equal("NEW", Icons.get("a.lua", "file"))
    end)

    it("wires M.refresh() to User PackChanged", function()
        stub("nvim-web-devicons", {
            get_icon = function()
                return "OLD"
            end,
        })
        Icons._reset()
        -- Any file lookup installs the hook (never at module load).
        assert.are.equal("OLD", Icons.get("a.lua", "file"))

        local hook
        for _, candidate in ipairs(vim.api.nvim_get_autocmds({ event = "User", pattern = "PackChanged" })) do
            if type(candidate.desc) == "string" and candidate.desc:find("pi:", 1, true) == 1 then
                hook = candidate
            end
        end
        assert.is_not_nil(hook)

        stub("nvim-web-devicons", {
            get_icon = function()
                return "NEW"
            end,
        })
        hook.callback({ event = "User", pattern = "PackChanged", match = "PackChanged" })

        assert.are.equal("NEW", Icons.get("a.lua", "file"))
    end)

    it("keeps one cache entry per file name when there is no extension", function()
        -- devicons keys some icons on the bare name (`Makefile`, `.gitignore`),
        -- so two extensionless names must not share one entry — and the name is
        -- case-sensitive, so `Makefile` and `makefile` are separate entries.
        stub("nvim-web-devicons", {
            get_icon = function(name)
                return name == "Makefile" and "M" or "D"
            end,
        })
        Icons._reset()

        assert.are.equal("M", Icons.get("Makefile", "file"))
        assert.are.equal("D", Icons.get(".gitignore", "file"))
        assert.are.equal("D", Icons.get("makefile", "file"))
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

    it("treats a partially built config as icons on", function()
        Config.setup({})
        Config.options.completion = nil

        assert.is_true(Icons.enabled())
    end)
end)
