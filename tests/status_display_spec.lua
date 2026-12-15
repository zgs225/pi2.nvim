-- Shared status display formatting: provider aliases/tags and thinking labels.

local Config = require("pi.config")
local StatusDisplay = require("pi.status_display")

describe("status_display", function()
    before_each(function()
        Config.setup({})
    end)

    after_each(function()
        Config.setup({})
    end)

    describe("provider_alias", function()
        it("maps a provider through the shipped provider_aliases table", function()
            assert.are.equal("cpa", StatusDisplay.provider_alias("cliproxyapi"))
        end)

        it("falls back to the full provider id when unmapped", function()
            assert.are.equal("anthropic", StatusDisplay.provider_alias("anthropic"))
        end)

        it("returns nil for a non-string or empty provider", function()
            assert.is_nil(StatusDisplay.provider_alias(nil))
            assert.is_nil(StatusDisplay.provider_alias(""))
            assert.is_nil(StatusDisplay.provider_alias("   "))
        end)

        it("reads the alias map at call time", function()
            Config.setup({ statusline = { components = { model = { provider_aliases = { foo = "bar" } } } } })
            assert.are.equal("bar", StatusDisplay.provider_alias("foo"))
        end)

        it("trims the alias and strips a leading @", function()
            Config.setup({
                statusline = { components = { model = { provider_aliases = { foo = "  @bar  " } } } },
            })
            assert.are.equal("bar", StatusDisplay.provider_alias("foo"))
        end)

        it("ignores a blank alias and keeps the full provider id", function()
            for _, blank in ipairs({ "   ", "@", " @ " }) do
                Config.setup({
                    statusline = { components = { model = { provider_aliases = { foo = blank } } } },
                })
                assert.are.equal("foo", StatusDisplay.provider_alias("foo"), "blank alias: " .. vim.inspect(blank))
            end
        end)

        it("falls back to the provider id when the map is absent", function()
            Config.options.statusline.components.model.provider_aliases = nil
            assert.are.equal("cliproxyapi", StatusDisplay.provider_alias("cliproxyapi"))
        end)
    end)

    describe("provider_tag", function()
        it("renders a bare @alias", function()
            assert.are.equal("@cpa", StatusDisplay.provider_tag("cpa"))
        end)

        it("qualifies the alias with a host", function()
            assert.are.equal("@cpa:api.example.com", StatusDisplay.provider_tag("cpa", "api.example.com"))
        end)

        it("ignores an empty host and normalizes a leading @ on the alias", function()
            assert.are.equal("@cpa", StatusDisplay.provider_tag("@cpa", ""))
            assert.are.equal("@cpa", StatusDisplay.provider_tag("  @cpa  "))
        end)

        it("returns nil for a missing or blank alias", function()
            assert.is_nil(StatusDisplay.provider_tag(nil))
            assert.is_nil(StatusDisplay.provider_tag(""))
            assert.is_nil(StatusDisplay.provider_tag("@"))
        end)
    end)

    describe("provider_suffix", function()
        it("resolves the alias then renders the tag", function()
            assert.are.equal("@cpa", StatusDisplay.provider_suffix("cliproxyapi"))
        end)

        it("keeps the host qualifier", function()
            assert.are.equal(
                "@cpa:gateway.internal:8080",
                StatusDisplay.provider_suffix("cliproxyapi", "gateway.internal:8080")
            )
        end)

        it("returns nil for an unusable provider", function()
            assert.is_nil(StatusDisplay.provider_suffix(nil))
            assert.is_nil(StatusDisplay.provider_suffix(""))
        end)
    end)

    describe("thinking", function()
        it("renders every default level as its lowercase word with the level highlight", function()
            local cases = {
                { level = "off", text = "off", hl = "PiThinkingOff" },
                { level = "minimal", text = "minimal", hl = "PiThinkingMinimal" },
                { level = "low", text = "low", hl = "PiThinkingLow" },
                { level = "medium", text = "medium", hl = "PiThinkingMedium" },
                { level = "high", text = "high", hl = "PiThinkingHigh" },
                { level = "xhigh", text = "xhigh", hl = "PiThinkingXhigh" },
                { level = "max", text = "max", hl = "PiThinkingMax" },
            }
            for _, case in ipairs(cases) do
                local display, hl = StatusDisplay.thinking(case.level)
                assert.are.equal(case.text, display)
                assert.are.equal(case.hl, hl)
            end
        end)

        it("still renders the words and level highlights without a config table", function()
            Config.options.statusline = {}
            assert.are.equal("high", StatusDisplay.thinking("high"))
            assert.are.equal("PiThinkingHigh", select(2, StatusDisplay.thinking("high")))
        end)

        it("uses PiStatusLine when colored is false", function()
            Config.options.statusline.components.thinking.colored = false
            assert.are.equal("high", StatusDisplay.thinking("high"))
            assert.are.equal("PiStatusLine", select(2, StatusDisplay.thinking("high")))
        end)

        it("adds a top-level icon when configured", function()
            Config.options.statusline.components.thinking.icon = "★"
            assert.are.equal("★ medium", StatusDisplay.thinking("medium"))
        end)

        it("adds no icon with the shipped icon = false default", function()
            assert.are.equal("off", StatusDisplay.thinking("off"))
        end)

        it("honours per-level icon, text and hl overrides", function()
            Config.options.statusline.components.thinking.levels.high = {
                icon = "★",
                text = "HI",
                hl = "MyHighHl",
            }
            local display, hl = StatusDisplay.thinking("high")
            assert.are.equal("★ HI", display)
            assert.are.equal("MyHighHl", hl)
        end)

        it("suppresses a top-level icon with an explicit empty level icon", function()
            Config.options.statusline.components.thinking.icon = "★"
            Config.options.statusline.components.thinking.levels.low = { icon = "" }
            assert.are.equal("low", StatusDisplay.thinking("low"))
        end)

        it("uses per-level text overrides for the shipped lowercase words", function()
            Config.options.statusline.components.thinking.levels.low = { text = "LOW" }
            local display, hl = StatusDisplay.thinking("low")
            assert.are.equal("LOW", display)
            assert.are.equal("PiThinkingLow", hl)
        end)

        it("falls back to the level and PiThinking for an unknown level", function()
            local display, hl = StatusDisplay.thinking("ultra")
            assert.are.equal("ultra", display)
            assert.are.equal("PiThinking", hl)
        end)
    end)
end)
