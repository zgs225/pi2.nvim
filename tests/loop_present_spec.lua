-- Unit tests for pi.loop_present (pure presentation helpers, zero I/O).

local P = require("pi.loop_present")

---@param text string
---@return boolean
local function valid_utf8(text)
    local i = 1
    local n = #text
    while i <= n do
        local b = text:byte(i)
        local len = 1
        if b < 0x80 then
            len = 1
        elseif b >= 0xC2 and b <= 0xDF then
            len = 2
        elseif b >= 0xE0 and b <= 0xEF then
            len = 3
        elseif b >= 0xF0 and b <= 0xF4 then
            len = 4
        else
            return false
        end
        if i + len - 1 > n then
            return false
        end
        for j = 1, len - 1 do
            local cb = text:byte(i + j)
            if not cb or cb < 0x80 or cb > 0xBF then
                return false
            end
        end
        i = i + len
    end
    return true
end

---@param text string
---@return string[]
local function lines_of(text)
    return vim.split(text, "\n", { plain = true })
end

describe("pi.loop_present", function()
    describe("display_width", function()
        it("returns 0 for nil and empty input", function()
            assert.are.equal(0, P.display_width(nil))
            assert.are.equal(0, P.display_width(""))
        end)

        it("measures ASCII, CJK and emoji without error", function()
            assert.are.equal(5, P.display_width("hello"))
            assert.is_true(P.display_width("中文") >= 2)
            local emoji = P.display_width("🚀")
            assert.is_true(type(emoji) == "number" and emoji >= 1)
        end)

        it("falls back to a UTF-8 character count when strdisplaywidth fails", function()
            local original = vim.fn.strdisplaywidth
            vim.fn.strdisplaywidth = function()
                error("unavailable")
            end
            local ok, width = pcall(P.display_width, "中文")
            vim.fn.strdisplaywidth = original
            assert.is_true(ok)
            assert.are.equal(2, width)
        end)
    end)

    describe("truncate_width", function()
        it("returns empty for non-positive widths", function()
            assert.are.equal("", P.truncate_width("hello", 0))
            assert.are.equal("", P.truncate_width("hello", -5))
        end)

        it("keeps text that already fits, including trailing spaces", function()
            assert.are.equal("hello", P.truncate_width("hello", 5))
            assert.are.equal("ab  ", P.truncate_width("ab  ", 4))
        end)

        it("truncates ASCII with the ellipsis inside the width budget", function()
            local out = P.truncate_width("hello world", 8)
            assert.are.equal("hello w…", out)
            assert.is_true(P.display_width(out) <= 8)
        end)

        it("supports custom ellipsis strings", function()
            local out = P.truncate_width("abcdef", 5, "...")
            assert.are.equal("ab...", out)
            assert.is_true(P.display_width(out) <= 5)
        end)

        it("never splits a UTF-8 character", function()
            local out = P.truncate_width("中文测试内容", 5)
            assert.are.equal("中文…", out)
            assert.is_true(valid_utf8(out))
            assert.is_true(P.display_width(out) <= 5)
        end)

        it("truncates emoji without error and respects the width budget", function()
            local out = P.truncate_width("🚀🚀🚀🚀", 5)
            assert.is_true(valid_utf8(out))
            assert.is_true(P.display_width(out) <= 5)
            assert.is_truthy(out:find("…", 1, true))
        end)
    end)

    describe("clean_inline", function()
        it("strips ANSI escapes, CR and control bytes and collapses whitespace", function()
            local raw = "\27[31mRed\27[0m\r\n\tnext\1 step"
            assert.are.equal("Red next step", P.clean_inline(raw))
        end)

        it("turns Markdown links and images into their labels", function()
            local raw = "See [docs](https://example.com/a) and ![logo](img.png)"
            assert.are.equal("See docs and logo", P.clean_inline(raw))
        end)

        it("flattens bold, italic, strike and inline code markers", function()
            local raw = "**bold** __strong__ *italic* _em_ ~~old~~ `code`"
            assert.are.equal("bold strong italic em old code", P.clean_inline(raw))
        end)

        it("strips heading hashes and list prefixes", function()
            assert.are.equal("Title", P.clean_inline("## Title"))
            assert.are.equal("one two three", P.clean_inline("- one\n* two\n1. three"))
        end)

        it("preserves plain text, punctuation, snake_case and arithmetic", function()
            local plain = "中文，English 123! (test) foo_bar_baz 2*3*4"
            assert.are.equal(plain, P.clean_inline(plain))
        end)

        it("returns empty for nil and whitespace-only input", function()
            assert.are.equal("", P.clean_inline(nil))
            assert.are.equal("", P.clean_inline("  \n\t "))
        end)
    end)

    describe("headline", function()
        it("extracts the first meaningful line and cleans inline Markdown", function()
            local text = "\n```lua\n# Fix **login** bug\n```\nmore text"
            assert.are.equal("Fix login bug", P.headline(text))
        end)

        it("skips blank lines, fence markers and horizontal rules", function()
            local text = "\n---\n\n~~~\nTitle after fence\n~~~\n"
            assert.are.equal("Title after fence", P.headline(text))
        end)

        it("returns nil when there is no readable content", function()
            assert.is_nil(P.headline(""))
            assert.is_nil(P.headline("   \n---\n\n~~~\n"))
        end)

        it("truncates to the display width with an ellipsis", function()
            local out = P.headline(string.rep("中", 12), 10)
            assert.is_truthy(out)
            assert.is_true(P.display_width(out) <= 10)
            assert.is_true(valid_utf8(out))
            assert.is_truthy(out:find("…", 1, true))
            local default_out = P.headline(string.rep("a", 100))
            assert.is_true(P.display_width(default_out) <= 80)
            assert.is_truthy(default_out:find("…", 1, true))
        end)
    end)

    describe("excerpt", function()
        it("returns a cleaned single-line summary with punctuation kept", function()
            local raw = "**Done**: [see](https://example.com). 完成！\nnext line"
            local out = P.excerpt(raw)
            assert.are.equal("Done: see. 完成！ next line", out)
            assert.is_nil(out:find("\n"))
        end)

        it("truncates to the default 240 display width", function()
            local out = P.excerpt(string.rep("x", 300))
            assert.is_truthy(out)
            assert.is_true(P.display_width(out) <= 240)
            assert.is_truthy(out:find("…", 1, true))
        end)

        it("returns nil for empty input and respects a custom width", function()
            assert.is_nil(P.excerpt(""))
            assert.is_nil(P.excerpt(nil))
            local out = P.excerpt("abcdefghij", 6)
            assert.are.equal("abcde…", out)
        end)
    end)

    describe("report_preview", function()
        it("removes ANSI and fences, strips heading hashes, keeps list markers and flattens Markdown", function()
            local raw = table.concat({
                "\27[31m# 标题\27[0m",
                "```lua",
                'print("hi")',
                "```",
                "- **one** item",
                "* two",
                "• bullet",
                "See [link](https://x)",
            }, "\n")
            local out = P.report_preview(raw, { max_width = 40, max_lines = 10 })
            local lines = lines_of(out)
            assert.are.equal("标题", lines[1])
            assert.are.equal('print("hi")', lines[2])
            assert.is_truthy(out:find("- one item", 1, true))
            assert.is_truthy(out:find("- two", 1, true))
            assert.is_truthy(out:find("• bullet", 1, true))
            assert.is_truthy(out:find("See link", 1, true))
            assert.is_nil(out:find("```", 1, true))
            assert.is_nil(out:find("\27", 1, true))
        end)

        it("wraps CJK by display width without breaking UTF-8", function()
            local raw = string.rep("中文测试", 20) .. "\n" .. string.rep("abcdef", 30)
            local out = P.report_preview(raw, { max_width = 10, max_lines = 50 })
            local lines = lines_of(out)
            assert.is_true(#lines > 1)
            for _, line in ipairs(lines) do
                assert.is_true(P.display_width(line) <= 10)
                assert.is_true(valid_utf8(line))
            end
        end)

        it("caps lines and marks overflow with an ellipsis on the last line", function()
            local raw = "one\ntwo\nthree\nfour\nfive"
            local out = P.report_preview(raw, { max_width = 20, max_lines = 3 })
            local lines = lines_of(out)
            assert.are.equal(3, #lines)
            assert.are.equal("three…", lines[3])
            for _, line in ipairs(lines) do
                assert.is_true(P.display_width(line) <= 20)
            end
        end)

        it("returns empty for empty or whitespace-only input", function()
            assert.are.equal("", P.report_preview(""))
            assert.are.equal("", P.report_preview("  \n\n "))
            assert.are.equal("", P.report_preview(nil))
        end)
    end)

    describe("title_from_prompt", function()
        it("returns the first meaningful line for English and Chinese prompts", function()
            assert.are.equal("Fix the deploy script", P.title_from_prompt("Fix the deploy script"))
            assert.are.equal(
                "修复部署脚本中的超时问题",
                P.title_from_prompt("修复部署脚本中的超时问题")
            )
        end)

        it("truncates long Chinese prompts with an ellipsis", function()
            local out = P.title_from_prompt(
                "修复部署脚本中的超时问题并补充完整的回归测试用例确保稳定运行"
            )
            assert.is_truthy(out)
            assert.is_true(P.display_width(out) <= 48)
            assert.is_true(valid_utf8(out))
            assert.is_truthy(out:find("…", 1, true))
        end)

        it("strips /loop and leading option/duration/subcommand tokens", function()
            assert.are.equal("修复登录 bug", P.title_from_prompt("/loop 10m max=3 修复登录 bug"))
            assert.are.equal("fix tests", P.title_from_prompt('/loop cron="0 9 * * 1-5" context=fresh fix tests'))
            assert.are.equal("ship it", P.title_from_prompt("/loop start 5m until=DONE ship it"))
        end)

        it("skips metadata lines and separators", function()
            local prompt = "\ncontext=fresh\nworkspace: /tmp/project\n---\n\n修复构建"
            assert.are.equal("修复构建", P.title_from_prompt(prompt))
        end)

        it("falls back to Fresh loop when nothing remains", function()
            assert.are.equal("Fresh loop", P.title_from_prompt(""))
            assert.are.equal("Fresh loop", P.title_from_prompt(nil))
            assert.are.equal("Fresh loop", P.title_from_prompt("/loop 10m"))
            assert.are.equal("Fresh loop", P.title_from_prompt("---\n\n"))
        end)
    end)

    describe("format_duration", function()
        it("formats seconds, minutes, hours and days at their boundaries", function()
            assert.are.equal("0s", P.format_duration(0))
            assert.are.equal("45s", P.format_duration(45000))
            assert.are.equal("59s", P.format_duration(59999))
            assert.are.equal("1m", P.format_duration(60000))
            assert.are.equal("5m", P.format_duration(5 * 60000))
            assert.are.equal("38m", P.format_duration(38 * 60000))
            assert.are.equal("1h", P.format_duration(3600000))
            assert.are.equal("2h", P.format_duration(2 * 3600000))
            assert.are.equal("1h32m", P.format_duration(3600000 + 32 * 60000))
            assert.are.equal("1d", P.format_duration(86400000))
            assert.are.equal("1d3h", P.format_duration(86400000 + 3 * 3600000))
            assert.are.equal("2d", P.format_duration(2 * 86400000))
        end)

        it("treats negative and invalid values as 0s", function()
            assert.are.equal("0s", P.format_duration(-1))
            assert.are.equal("0s", P.format_duration(nil))
            assert.are.equal("0s", P.format_duration("abc"))
            assert.are.equal("0s", P.format_duration(math.huge))
            assert.are.equal("0s", P.format_duration(0 / 0))
        end)
    end)

    describe("status_label", function()
        it("maps known statuses", function()
            assert.are.equal("finished", P.status_label("completed"))
            assert.are.equal("finished", P.status_label("finished"))
            assert.are.equal("running", P.status_label("running"))
            assert.are.equal("failed", P.status_label("failed"))
            assert.are.equal("aborted", P.status_label("aborted"))
            assert.are.equal("interrupted", P.status_label("interrupted"))
        end)

        it("returns tostring for unknown or nil statuses", function()
            assert.are.equal("unknown", P.status_label(nil))
            assert.are.equal("waiting", P.status_label("waiting"))
            assert.are.equal("42", P.status_label(42))
        end)
    end)
end)
