-- The prompt label rendering (pi.ui.chat.decorators).
--
-- A resolvable @mention keeps its `PiMention` highlight over `@path#L…` and
-- additionally gets exactly ONE label extmark over the PATH BYTES only: it
-- conceals them (`conceal = ""`) and inserts a glyph (when icons are on) plus
-- the shortest unique trailing path as inline virtual text. Concealing is the
-- mechanism — the original cells collapse (0 width at conceallevel=2) and the
-- label is spliced in, so the line gets SHORTER. Nothing is ever padded: a
-- label wider than the path it replaces is refused, and the `@` plus any `#L…`
-- suffix stay outside the concealed range.
--
-- The mention the cursor sits in keeps its raw path, an unresolvable or provider
-- mention gets no label, and either label option being off means no label at
-- all. Conceal needs `conceallevel >= 2` AND — on the cursor line only — the
-- current mode's letter in `'concealcursor'`, so a window below that, or a
-- cursor line whose mode is not listed, gets no label either: without conceal
-- the label would be ADDED next to the still-visible path and the mention would
-- read twice.
--
-- Resolution is stubbed (`pi.cache.files.exists`), so the spec needs no
-- filesystem, no session and no git: a pass only ever looks at the mentions of
-- its own buffer.

local Config = require("pi.config")
local Decorators = require("pi.ui.chat.decorators")
local FilesCache = require("pi.cache.files")
local Icons = require("pi.icons")

describe("prompt mention labels", function()
    local orig_exists = FilesCache.exists
    local orig_manager = package.loaded["pi.sessions.manager"]

    ---@type integer?
    local buf
    ---@type integer?
    local win
    ---@type integer
    local ns
    --- Resolution answers: `true` is a file, `"dir"` a directory.
    ---@type table<string, true|"dir">
    local resolvable

    --- Create a scratch prompt buffer with `lines` and display it in a float.
    ---@param lines string[]
    local function open(lines)
        buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].buftype = "nofile"
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        win = vim.api.nvim_open_win(buf, true, {
            relative = "editor",
            row = 1,
            col = 0,
            width = 80,
            height = #lines + 1,
            style = "minimal",
        })
        -- What the π layout does for its prompt window
        -- (`lua/pi/ui/chat/layout.lua`, `set_win_opts`): the label mechanism
        -- requires it, and below it the code deliberately draws no label.
        vim.wo[win].conceallevel = 2
        -- Same source: the cursor line only conceals when the current mode is
        -- listed, so the specs that expect a label on the cursor line must arm
        -- this (the concealcursor specs below deliberately disarm it).
        vim.wo[win].concealcursor = "nvic"
        -- Outside every mention by default: a path starts at least one byte past
        -- the "@".
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
    end

    --- Every extmark of the decorator namespace.
    ---@return table[]
    local function marks()
        return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    end

    --- Extmarks carrying a `PiMention` highlight.
    ---@return table[]
    local function mentions()
        local out = {}
        for _, mark in ipairs(marks()) do
            if mark[4].hl_group == "PiMention" then
                out[#out + 1] = mark
            end
        end
        return out
    end

    --- Label extmarks as `{ row, col, end_col, pos, conceal, chunks }`,
    --- chunks as `{ text, hl }`.
    ---@return table[]
    local function labels()
        local out = {}
        for _, mark in ipairs(marks()) do
            local details = mark[4]
            if details.virt_text then
                local chunks = {}
                for _, chunk in ipairs(details.virt_text) do
                    chunks[#chunks + 1] = { chunk[1], chunk[2] }
                end
                out[#out + 1] = {
                    row = mark[2],
                    col = mark[3],
                    end_col = details.end_col,
                    pos = details.virt_text_pos,
                    conceal = details.conceal,
                    chunks = chunks,
                }
            end
        end
        return out
    end

    --- Rendered display width of a label's chunks.
    ---@param chunks table[]
    ---@return integer
    local function chunks_width(chunks)
        local width = 0
        for _, chunk in ipairs(chunks) do
            width = width + vim.fn.strdisplaywidth(chunk[1])
        end
        return width
    end

    --- The label text of a label extmark: its `PiMention` chunk without the
    --- leading space the glyph chunk contributes.
    ---@param mark table
    ---@return string?
    local function label_text(mark)
        for _, chunk in ipairs(mark.chunks) do
            if chunk[2] == "PiMention" then
                return (chunk[1]:gsub("^ ", ""))
            end
        end
        return nil
    end

    --- The invariants every drawn label holds.
    ---@param mark table
    ---@param path string the path its concealed range covers
    local function assert_label_shape(mark, path)
        assert.are.equal("", mark.conceal)
        assert.are.equal("inline", mark.pos)
        assert.are.equal(mark.col + #path, mark.end_col)
        for _, chunk in ipairs(mark.chunks) do
            assert.is_not_nil(chunk[2], "chunk without a highlight group: " .. vim.inspect(chunk))
            assert.is_not_nil(chunk[1]:match("%S"), "blank padding chunk: " .. vim.inspect(chunk))
        end
        -- Never wider than the path it conceals: a label may not grow the line.
        assert.is_true(chunks_width(mark.chunks) <= vim.fn.strdisplaywidth(path))
    end

    --- The set of rows (0-based) carrying a label extmark.
    ---@return table<integer, true>
    local function label_rows()
        local out = {}
        for _, mark in ipairs(labels()) do
            out[mark.row] = true
        end
        return out
    end

    --- The set of rows (0-based) carrying a `PiMention` highlight.
    ---@return table<integer, true>
    local function mention_rows()
        local out = {}
        for _, mark in ipairs(mentions()) do
            out[mark[2]] = true
        end
        return out
    end

    before_each(function()
        Config.setup({})
        Icons._reset()
        package.loaded["pi.sessions.manager"] = {
            get = function()
                return nil
            end,
        }
        resolvable = { ["lua/pi/init.lua"] = true }
        -- Value semantics mirror the real `M.exists`: `true` is a file, `"dir"` a
        -- directory, an absent key does not resolve at all.
        FilesCache.exists = function(path)
            local answer = resolvable[path]
            if answer == nil then
                return false, nil
            end
            return true, answer == "dir"
        end
        ns = vim.api.nvim_get_namespaces()["pi-prompt-decorators"]
    end)

    after_each(function()
        if win and vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_close, win, true)
        end
        if buf and vim.api.nvim_buf_is_valid(buf) then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
        win, buf = nil, nil
        FilesCache.exists = orig_exists
        package.loaded["pi.sessions.manager"] = orig_manager
        Icons._reset()
        Config.setup({})
    end)

    it("conceals the path bytes and inserts glyph + label inline", function()
        local line = "look at @lua/pi/init.lua please"
        open({ line })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        local mark = found[1]

        -- "look at " is 9 bytes, so the "@" is col 8 and the path starts at 9.
        -- Asserted against the raw line: the concealed range is the path, the
        -- "@" is just before it and a space just after it.
        assert.are.equal(9, mark.col)
        assert.are.equal(24, mark.end_col)
        assert.are.equal("lua/pi/init.lua", line:sub(mark.col + 1, mark.end_col))
        assert.are.equal("@", line:sub(mark.col, mark.col))
        assert.are.equal(" ", line:sub(mark.end_col + 1, mark.end_col + 1))
        assert_label_shape(mark, "lua/pi/init.lua")

        -- A lone basename is already unique, so the whole prefix is concealed.
        assert.are.equal("init.lua", label_text(mark))
        local glyph = Icons.get("lua/pi/init.lua", "file")
        assert.are.equal(2, #mark.chunks)
        assert.same({ glyph, "PiPathIcon" }, mark.chunks[1])
        assert.same({ " init.lua", "PiMention" }, mark.chunks[2])

        -- The existing highlight is still there, and the buffer is untouched.
        assert.are.equal(1, #mentions())
        assert.are.equal(line, vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1])
    end)

    it("leaves the #L range suffix out of the concealed range", function()
        local line = "see @lua/pi/init.lua#L10-20 now"
        open({ line })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        local mark = found[1]
        assert.are.equal(5, mark.col)
        assert.are.equal(5 + #"lua/pi/init.lua", mark.end_col)
        -- The suffix sits right after the concealed path and stays visible; so
        -- does the "@" right before it.
        assert.are.equal("@", line:sub(mark.col, mark.col))
        assert.are.equal("#L10-20", line:sub(mark.end_col + 1, mark.end_col + 7))
        assert.are.equal("init.lua", label_text(mark))
        assert_label_shape(mark, "lua/pi/init.lua")

        -- The highlight still covers the suffix; the label does not.
        assert.are.equal(5 + #"lua/pi/init.lua#L10-20", mentions()[1][4].end_col)
    end)

    it("hides the label while the cursor is in or at either end of the path", function()
        open({ "look at @lua/pi/init.lua please" })
        -- Path bytes are cols [9, 24]; 9 is its start, 24 its exclusive end.
        for _, col in ipairs({ 9, 12, 24 }) do
            vim.api.nvim_win_set_cursor(win, { 1, col })
            Decorators.update(buf)
            assert.are.equal(0, #labels(), "cursor at col " .. col)
            assert.are.equal(1, #mentions())
        end

        -- One column past the end is not the mention any more.
        vim.api.nvim_win_set_cursor(win, { 1, 25 })
        Decorators.update(buf)
        assert.are.equal(1, #labels())
    end)

    it("draws no label on the cursor line when 'concealcursor' misses the mode", function()
        resolvable["lua/pi/ui/init.lua"] = true
        -- A leading word keeps col 0 outside every mention, so the cursor can
        -- sit on a mention's row without being inside the mention.
        open({ "top @lua/pi/init.lua one", "bottom @lua/pi/ui/init.lua two" })
        -- Vim's default: nothing concealed on the cursor line, whatever the mode.
        vim.wo[win].concealcursor = ""

        -- Cursor on the first mention's row: the row keeps its raw path, so no
        -- label may be inserted there — while the highlight stays.
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
        Decorators.update(buf)

        assert.is_nil(label_rows()[0], "labelled cursor row with concealcursor=''")
        assert.is_true(label_rows()[1] == true, "the non-cursor row keeps its label")
        assert.is_true(mention_rows()[0] == true and mention_rows()[1] == true, "PiMention stays on both rows")

        -- The suppression follows the cursor to the other row.
        vim.api.nvim_win_set_cursor(win, { 2, 0 })
        Decorators.update(buf)

        assert.is_true(label_rows()[0] == true, "the non-cursor row keeps its label")
        assert.is_nil(label_rows()[1], "labelled cursor row with concealcursor=''")
        assert.is_true(mention_rows()[0] == true and mention_rows()[1] == true, "PiMention stays on both rows")

        -- What π's own windows set: the cursor line conceals too, so both rows
        -- get their label again.
        vim.wo[win].concealcursor = "nvic"
        for row = 1, 2 do
            vim.api.nvim_win_set_cursor(win, { row, 0 })
            Decorators.update(buf)
            assert.are.equal(2, #labels(), "concealcursor=nvic, cursor on row " .. row)
            assert.are.equal(2, #mentions(), "concealcursor=nvic, cursor on row " .. row)
        end
    end)

    it("hides the label for a cursor anywhere in the path or the #L suffix", function()
        local line = "see @lua/pi/init.lua#L10-20 now"
        open({ line })
        -- Conceal is armed on the cursor line, so any suppression below can only
        -- come from the cursor being inside the mention.
        vim.wo[win].concealcursor = "nvic"

        -- 0-based: "see " is 4 bytes, so the "@" is col 4, the path occupies
        -- [5, 20) and the suffix [20, 27); the space after it is col 27.
        local path_start = line:find("lua/pi/init.lua", 1, true) - 1
        local suffix_start = line:find("#L10-20", 1, true) - 1
        local mention_end = suffix_start + #"#L10-20"
        assert.are.equal(5, path_start)
        assert.are.equal(20, suffix_start)
        assert.are.equal(27, mention_end)

        local suppressed = { path_start, path_start + 4, suffix_start - 1, suffix_start, suffix_start + 3, mention_end }
        local drawn = { 0, path_start - 1, mention_end + 1 }

        local function label_count(col)
            vim.api.nvim_win_set_cursor(win, { 1, col })
            Decorators.update(buf)
            return #labels()
        end

        -- Inside the path and inside the `#L…` suffix: the mention is being
        -- edited, so it shows its real path and gets no label.
        for _, col in ipairs(suppressed) do
            assert.are.equal(0, label_count(col), "cursor at col " .. col .. " is inside the mention")
            assert.are.equal(1, #mentions(), "the highlight is unconditional (col " .. col .. ")")
        end

        -- Past the space following the mention the label is back.
        for _, col in ipairs(drawn) do
            assert.are.equal(1, label_count(col), "cursor at col " .. col .. " is outside the mention")
        end
    end)

    it("gives an unresolvable mention neither a highlight nor a label", function()
        open({ "@nope/missing.lua" })
        Decorators.update(buf)

        assert.are.equal(0, #marks())
    end)

    it("disambiguates two mentions with the same basename by parent segment", function()
        resolvable["lua/pi/ui/init.lua"] = true
        open({ "@lua/pi/init.lua", "@lua/pi/ui/init.lua" })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(2, #found)
        local texts = { label_text(found[1]), label_text(found[2]) }
        table.sort(texts)
        assert.same({ "pi/init.lua", "ui/init.lua" }, texts)
        assert_label_shape(found[1], "lua/pi/init.lua")
        assert_label_shape(found[2], "lua/pi/ui/init.lua")
    end)

    it("keeps the buffer-wide disambiguation while one mention is edited", function()
        resolvable["lua/pi/ui/init.lua"] = true
        open({ "@lua/pi/init.lua", "@lua/pi/ui/init.lua" })
        -- Cursor on the first byte of the first mention's path.
        vim.api.nvim_win_set_cursor(win, { 1, 1 })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        assert.are.equal(1, found[1].row)
        -- The edited mention drops out of the drawing, but it still counts for
        -- uniqueness, so its neighbour keeps the shorter "ui/init.lua".
        assert.are.equal("ui/init.lua", label_text(found[1]))
    end)

    it("marks a directory mention with the directory glyph", function()
        resolvable["lua/pi/"] = true
        open({ "@lua/pi/ here" })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        assert.are.equal(2, #found[1].chunks)
        assert.same({ Icons.get("lua/pi/", "dir"), "PiPathIconDir" }, found[1].chunks[1])
        assert.are.equal("pi/", label_text(found[1]))
        assert_label_shape(found[1], "lua/pi/")
    end)

    it("uses the directory glyph for a directory written without a trailing slash", function()
        -- `@lua/pi` is an ordinary way to mention a directory; the resolver's
        -- second return value classifies it, so the glyph is not guessed from
        -- the text.
        resolvable["lua/pi"] = "dir"
        open({ "@lua/pi here" })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        assert.same({ Icons.get("lua/pi", "dir"), "PiPathIconDir" }, found[1].chunks[1])
        -- Still the path bytes only, never the "@".
        assert.are.equal(1, found[1].col)
        assert.are.equal(1 + #"lua/pi", found[1].end_col)
    end)

    it("gives a provider mention its highlight and no label", function()
        -- Icons off on purpose: the provider name then renders exactly as wide
        -- as itself, so a label WOULD fit were it treated as a path.
        Config.options.completion.icons = false
        Config.options.mention_providers = {
            todos = function()
                return "TODO: x"
            end,
        }
        open({ "check @todos and @lua/pi/init.lua" })
        Decorators.update(buf)

        -- A provider is not a path: it keeps its highlight and gets no glyph,
        -- no label and no concealment. The one label is the real file.
        assert.are.equal(2, #mentions())
        local found = labels()
        assert.are.equal(1, #found)
        assert.are.equal("init.lua", label_text(found[1]))
        -- The label's range is the real path, past the provider mention.
        local at = ("check @todos and @lua/pi/init.lua"):find("@lua", 1, true)
        assert.are.equal(at, found[1].col)
        assert.are.equal(at + #"lua/pi/init.lua", found[1].end_col)
    end)

    it("keeps provider mentions out of the label scope", function()
        -- A provider name that would collide with a real basename: were it fed
        -- to `Labels.unique`, the real mention would grow to `pi/init.lua`.
        Config.options.mention_providers = {
            ["init.lua"] = function()
                return "provider text"
            end,
        }
        open({ "@init.lua then @lua/pi/init.lua" })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        assert.are.equal("init.lua", label_text(found[1]))
    end)

    it("drops the glyph chunk when completion.icons is off", function()
        Config.options.completion.icons = false
        open({ "look at @lua/pi/init.lua please" })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        -- The label chunk is the only chunk: no glyph and no leading space.
        assert.are.equal(1, #found[1].chunks)
        assert.same({ "init.lua", "PiMention" }, found[1].chunks[1])
        assert_label_shape(found[1], "lua/pi/init.lua")
    end)

    it("renders a CJK path with nvim's own width arithmetic", function()
        -- Byte length (16) and display width (12) differ, so an implementation
        -- that counted bytes would either refuse the label or mismeasure it.
        local path = "文档/说明.md"
        resolvable[path] = true
        open({ "@" .. path .. " ok" })
        Decorators.update(buf)

        local found = labels()
        assert.are.equal(1, #found)
        -- The concealed range is still the PATH BYTES, not its display width.
        assert.are.equal(1, found[1].col)
        assert.are.equal(1 + #path, found[1].end_col)
        assert.are.equal("说明.md", label_text(found[1]))
        assert_label_shape(found[1], path)
    end)

    it("skips the label when it would be wider than the path", function()
        resolvable["a"] = true
        open({ "see @a now" })
        Decorators.update(buf)

        -- Glyph + space + "a" cannot fit in one column, so the existing
        -- highlight stands instead of growing the line.
        assert.are.equal(0, #labels())
        assert.are.equal(1, #mentions())
    end)

    it("draws no label below conceallevel 2", function()
        open({ "look at @lua/pi/init.lua please" })
        local line = vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1]

        -- With conceal inactive the label would be ADDED next to the path and
        -- the mention would read twice, so nothing is drawn at all and the
        -- plain highlight stands.
        for _, level in ipairs({ 0, 1 }) do
            vim.wo[win].conceallevel = level
            Decorators.update(buf)
            assert.are.equal(0, #labels(), "conceallevel " .. level)
            assert.are.equal(1, #mentions(), "conceallevel " .. level)
            assert.are.equal("PiMention", mentions()[1][4].hl_group)
        end

        -- Back at 2 the label returns; the buffer was never touched.
        vim.wo[win].conceallevel = 2
        Decorators.update(buf)
        assert.are.equal(1, #labels())
        assert.are.equal(line, vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1])
    end)

    it("draws no label when prompt_labels is off", function()
        Config.options.completion.prompt_labels = false
        open({ "look at @lua/pi/init.lua please" })
        Decorators.update(buf)

        assert.are.equal(0, #labels())
        assert.are.equal(1, #mentions())
    end)

    it("draws no label when compact_paths is off", function()
        Config.options.completion.compact_paths = false
        open({ "look at @lua/pi/init.lua please" })
        Decorators.update(buf)

        assert.are.equal(0, #labels())
        assert.are.equal(1, #mentions())
    end)

    it("is idempotent across passes", function()
        open({ "@lua/pi/init.lua" })
        Decorators.update(buf)
        local first = marks()
        Decorators.update(buf)

        assert.are.equal(2, #first)
        assert.same(first, marks())
    end)
end)
