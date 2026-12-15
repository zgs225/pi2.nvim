-- Default highlight definitions for the statusline thinking levels: fixed
-- TokyoNight accents, bold only from high on.

local Highlights = require("pi.ui.highlights")

describe("thinking level highlights", function()
    before_each(function()
        Highlights.setup()
    end)

    it("defines the approved fixed colors and bold levels", function()
        local cases = {
            { name = "PiThinkingOff", fg = 0x565f89, bold = false },
            { name = "PiThinkingMinimal", fg = 0x7aa2f7, bold = false },
            { name = "PiThinkingLow", fg = 0x7dcfff, bold = false },
            { name = "PiThinkingMedium", fg = 0x73daca, bold = false },
            { name = "PiThinkingHigh", fg = 0xe0af68, bold = true },
            { name = "PiThinkingXhigh", fg = 0xff9e64, bold = true },
            { name = "PiThinkingMax", fg = 0xf7768e, bold = true },
        }
        for _, case in ipairs(cases) do
            local hl = vim.api.nvim_get_hl(0, { name = case.name, link = false })
            assert.are.equal(case.fg, hl.fg, case.name .. " needs its fixed foreground")
            if case.bold then
                assert.is_true(hl.bold, case.name .. " should be bold")
            else
                assert.is_true(not hl.bold, case.name .. " should not be bold")
            end
        end
    end)
end)
