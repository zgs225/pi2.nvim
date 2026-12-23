-- Unit tests for the auto session title feature: runtime config publication
-- (pi.title), CLI injection of the bundled extension (pi.cli), and the pi
-- version floor (pi.compat). Pure logic only; no RPC, no UI.

local Cli = require("pi.cli")
local Compat = require("pi.compat")
local Title = require("pi.title")

describe("pi.title", function()
    local dir

    before_each(function()
        dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        Title._set_path(dir .. "/title-config")
    end)

    after_each(function()
        Title._set_path(nil)
        vim.fn.delete(dir, "rf")
    end)

    describe("published", function()
        it("returns nil without a runtime file", function()
            assert.is_nil(Title.published())
        end)

        it("round-trips defaults", function()
            Title.publish(nil)
            local cfg = Title.published()
            assert.is_true(cfg.enabled)
            assert.are.equal(40, cfg.maxChars)
            assert.is_nil(cfg.lang)
            assert.are.equal(32, cfg.maxWidth)
            assert.is_true(cfg.refine)
            assert.are.equal(2, cfg.refineAfterTurns)
            assert.are.equal(12, cfg.avoidSiblings)
        end)

        it("defaults maxWidth to 32 columns when nothing is published", function()
            Title.publish({ enabled = true })
            assert.are.equal(32, Title.published().maxWidth)
        end)

        it("round-trips max_width / refine / avoid_siblings", function()
            Title.publish({ max_width = 24, refine = false, avoid_siblings = 0, refine_after_turns = 5 })
            local cfg = Title.published()
            assert.are.equal(24, cfg.maxWidth)
            assert.is_false(cfg.refine)
            assert.are.equal(0, cfg.avoidSiblings)
            assert.are.equal(5, cfg.refineAfterTurns)
        end)

        it("falls back to 32 for a non-numeric max_width", function()
            Title.publish({ max_width = "wide" })
            assert.are.equal(32, Title.published().maxWidth)
        end)

        it("round-trips custom max_chars and lang", function()
            Title.publish({ enabled = true, max_chars = 25, lang = "zh-CN" })
            local cfg = Title.published()
            assert.is_true(cfg.enabled)
            assert.are.equal(25, cfg.maxChars)
            assert.are.equal("zh-CN", cfg.lang)
        end)

        it("round-trips a pinned generation model", function()
            Title.publish({ enabled = true, max_chars = 25, lang = "zh-CN", model = "openai/gpt-4o-mini" })
            local cfg = Title.published()
            assert.are.equal("openai/gpt-4o-mini", cfg.model)
            Title.publish({ enabled = true, model = "" })
            assert.is_nil(Title.published().model)
        end)

        it("persists an explicit disable", function()
            Title.publish({ enabled = false })
            local cfg = Title.published()
            assert.is_false(cfg.enabled)
        end)

        it("normalizes empty lang to nil and non-numeric max_chars to 40", function()
            Title.publish({ enabled = true, max_chars = "lots", lang = "" })
            local cfg = Title.published()
            assert.are.equal(40, cfg.maxChars)
            assert.is_nil(cfg.lang)
            assert.are.equal(32, cfg.maxWidth)
            assert.is_true(cfg.refine)
        end)

        it("clamps negative refine_after_turns and avoid_siblings to 0", function()
            Title.publish({ refine_after_turns = -3, avoid_siblings = -1 })
            local cfg = Title.published()
            assert.are.equal(0, cfg.refineAfterTurns)
            assert.are.equal(0, cfg.avoidSiblings)
        end)

        it("returns nil for a corrupt runtime file", function()
            local f = io.open(Title.state_path(), "w")
            f:write("not json")
            f:close()
            assert.is_nil(Title.published())
        end)
    end)
end)

describe("pi.title state_path", function()
    after_each(function()
        Title._set_path(nil)
    end)

    it("embeds the PID so concurrent nvim instances cannot clobber each other", function()
        local path = Title.state_path()
        assert.is_truthy(path:find("pi2nvim-title-config-", 1, true), "unexpected name: " .. path)
        assert.is_truthy(path:find(tostring(vim.fn.getpid()), 1, true), "missing PID: " .. path)
    end)

    it("still honours the test override", function()
        -- Built by the test itself: spelling a real location here is what the
        -- `spec-host-layout` gate forbids (G34).
        local override = vim.fn.tempname() .. "-title-test"
        Title._set_path(override)
        assert.are.equal(override, Title.state_path())
    end)
end)

describe("pi.cli title injection", function()
    it("injects the bundled title extension before --mode rpc", function()
        local cmd = Cli.command()
        local aug = table.concat(cmd, " ")
        assert.is_true(
            aug:find("--extension%s+%S+title%.ts", 1) ~= nil,
            "expected --extension <path>/extensions/title.ts"
        )
        local mode_idx = nil
        for i, part in ipairs(cmd) do
            if part == "--mode" then
                mode_idx = i
                break
            end
        end
        assert.is_not.is_nil(mode_idx)
        local title_idx = nil
        for i, part in ipairs(cmd) do
            if part:find("title[^/]*%.ts$") then
                title_idx = i
                break
            end
        end
        assert.is_not.is_nil(title_idx)
        assert.is_true(title_idx < mode_idx, "title extension must be injected before --mode")
    end)
end)

describe("pi.compat title floor", function()
    it("declares a version floor for the title extension", function()
        assert.are.equal("0.44.0", Compat.title_min_supported)
    end)
end)

-- Drift guard for the private fresh-context loop trigger. The prefix is spelled
-- in two languages (Lua sends it, TypeScript consumes it) and nothing at runtime
-- can compare them, so a typo in either file would silently make loop parents
-- unnamed again — the exact bug the trigger exists to fix.
describe("fresh-context loop title trigger", function()
    local function repo_root()
        return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
    end

    ---@param rel string
    ---@return string
    local function read(rel)
        local f = assert(io.open(repo_root() .. "/" .. rel, "r"))
        local text = assert(f:read("*a"))
        f:close()
        return text
    end

    it("declares the same prefix in lua/pi/loop.lua and extensions/title-core.ts", function()
        local lua_prefix = read("lua/pi/loop.lua"):match('local TITLE_TRIGGER_PREFIX = "([^"]+)"')
        local ts_prefix = read("extensions/title-core.ts"):match('LOOP_TITLE_TRIGGER_PREFIX = "([^"]+)"')
        assert.is_not_nil(lua_prefix, "lua/pi/loop.lua declares TITLE_TRIGGER_PREFIX")
        assert.is_not_nil(ts_prefix, "extensions/title-core.ts declares LOOP_TITLE_TRIGGER_PREFIX")
        assert.are.equal(lua_prefix, ts_prefix)
        -- One token plus a space: the Lua side concatenates the prompt directly.
        assert.is_true(ts_prefix:sub(-1) == " ", "the prefix must end with a space")
    end)

    it("is consumed by the extension's input handler, not by a turn_end phase", function()
        local body = read("extensions/title.ts")
        assert.is_truthy(body:find('pi.on("input"', 1, true), "title.ts registers an input handler")
        assert.is_truthy(body:find("parseLoopTitleTrigger", 1, true), "title.ts parses the trigger")
        -- The handler must always consume the trigger: a leaked private prompt
        -- would become a user message and start an agent run.
        assert.is_truthy(body:find('action: "handled"', 1, true), "the trigger answers handled")
    end)
end)
