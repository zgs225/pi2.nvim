--- Tool call rendering for chat history.

local Path = require("pi.path")
local Render = require("pi.ui.render")
local Ansi = require("pi.ui.chat.ansi")
local Tasks = require("pi.tasks")
local SubToolUi = require("pi.subsessions.tool_ui")
local TodoToolUi = require("pi.todo.tool_ui")
local AskStrings = require("pi.ask.strings")
local CodemodeToolUi = require("pi.codemode.tool_ui")

local M = {}

M.GLYPHS = {
    FOLD_OPEN = "▾ ",
    FOLD_CLOSE = "▸ ",
    -- Folder marker of a grouped run's per-file ledger header row (`.../path/`).
    FOLDER = "󰉋 ",
    INDENT = "  ",
    -- Legacy aliases for code that references old glyph names
    TOP = "▾ ",
    MID = "  ",
    SEP = "  ",
    BOT = "  ",
}

--- Per-tool nerd font icons (by codepoint so PUA glyphs never get lost in edits).
--- Falls back to config.labels.tool when a tool is not listed.
local nf = function(cp)
    return vim.fn.nr2char(cp, 1)
end
---@type table<string, string>
local TOOL_ICONS = {
    bash = nf(0xE795), -- nf-dev-terminal
    wait_task = nf(0xF051F), -- nf-md-timer_sand (blocking wait on a bash task)
    stop_task = nf(0xF04DB), -- nf-md-stop (model-side stop of a bash task)
    list_tasks = nf(0xF0279), -- nf-md-format-list-bulleted
    task_input = nf(0xF030C), -- nf-md-keyboard (writing to a bg task's stdin)
    ask = nf(0xF0186), -- nf-md-comment_question_outline (the model asks you a question)
    codemode = nf(0xF031E), -- nf-md-language_javascript
    read = nf(0xF0219), -- nf-md-file-document
    edit = nf(0xF03EB), -- nf-md-pencil
    write = nf(0xF0193), -- nf-md-content-save
    grep = nf(0xF0349), -- nf-md-magnify
    find = nf(0xF0869), -- nf-md-file-search
    glob = nf(0xF024B), -- nf-md-folder
    ls = nf(0xF024B), -- nf-md-folder
    web_fetch = nf(0xF0593), -- nf-md-web
    web_search = nf(0xF0349), -- nf-md-magnify
    fetch_content = nf(0xF059F), -- nf-md-web
    source_check = nf(0xF0565), -- nf-md-shield-check
    get_search_content = nf(0xF0866), -- nf-md-database-search
    vision = nf(0xF0208), -- nf-md-eye (vision-fallback description block)
    todo_write = nf(0xF0756), -- nf-md-format-list-checks
    -- Sub-agent family (Material Design outline set)
    list_subagents = nf(0xF0D0B), -- nf-md-account-group-outline
    read_subagent = nf(0xF0229), -- nf-md-file-eye-outline
    list_batches = nf(0xF0CB8), -- nf-md-format-list-numbered
    dispatch_subagents = nf(0xF0E6F), -- nf-md-source-branch
    message_subagent = nf(0xF036A), -- nf-md-message-text-outline
    poll_subagents = nf(0xF051C), -- nf-md-progress-clock
    wait_subagents = nf(0xF0955), -- nf-md-clock-check-outline
    stop_subagents = nf(0xF0680), -- nf-md-stop-circle-outline
}

--- Get the nerd font icon for a tool name.
---@param tool_name string
---@return string
function M.get_tool_icon(tool_name)
    return TOOL_ICONS[tool_name] or M.sanitize_text(require("pi.config").options.labels.tool)
end

---@param renderer pi.ToolRenderer
---@param args? table
---@return boolean
function M.is_inline(renderer, args)
    local inline = renderer.inline
    if inline == nil then
        return false
    end
    if type(inline) == "function" then
        return inline(args) == true
    end
    return inline == true
end

---@param tool_name string
---@param args? table
---@return string
function M.tool_display_name(tool_name, args)
    local renderer = M.get_renderer(tool_name)
    if renderer and renderer.display_name then
        local name = renderer.display_name(args)
        if type(name) == "string" and name ~= "" then
            return name
        end
    end
    if SubToolUi.is_subagent_tool(tool_name) then
        return SubToolUi.display_name(tool_name)
    end
    return tool_name
end

---@param text string?
---@return string
function M.sanitize_text(text)
    return Ansi.strip(text)
end

--- Collapse newlines for single-line buffer rows (nvim_buf_set_lines rejects `\n` in one item).
---@param text string?
---@return string
function M.flatten_line(text)
    text = M.sanitize_text(text)
    return (text:gsub("[\r\n]+", " "):gsub("%s+", " "))
end

--- An *optional* string argument as a renderer should read it: the value, or
--- `nil` when the model passed nothing real.
---
--- A JSON `null` already fails a `type(...) == "string"` check (it decodes to
--- `vim.NIL`), but models routinely **stringify** an optional argument they mean
--- to omit — the session tree of one author carries 130 `"until": "null"` and
--- not a single genuine needle among them — and echoing that placeholder back is
--- noise the reader cannot act on: `until "null"`, `/pat/ in null`.
---
--- Only the two serialization artifacts are treated as absent (`null`,
--- `undefined`, case-insensitively and after trimming). `none` / `nil` / `-` are
--- deliberately **not** on the list: they are ordinary words a real argument may
--- carry, and this helper feeds values a user reads, so it must stay predictable.
--- Arguments whose value *is* the content (`command`, `pattern`, `claim`,
--- `data`) never go through it.
---@param value any
---@return string? text the argument, or nil when it is absent, blank, or a null placeholder
function M.optional_arg(value)
    if type(value) ~= "string" then
        return nil
    end
    local trimmed = vim.trim(value)
    if trimmed == "" then
        return nil
    end
    local lower = trimmed:lower()
    if lower == "null" or lower == "undefined" then
        return nil
    end
    return value
end

--- Extract the raw (still escape-bearing) result text.
---
--- Sanitizing deliberately happens at the *write* step, not here: the output
--- renderers lex these strings with `ui/chat/ansi.lua` so SGR sequences become
--- colour spans. Anything that only measures or flattens the text goes through
--- `sanitize_text`/`flatten_line`, which strips.
---@param result? table
---@return string?
local function extract_result_text_raw(result)
    if not result or not result.content then
        return nil
    end
    -- Live events: result.content = [{type: "text", text: "..."}]
    -- Replay toolResult: msg.content may be a string or array of strings
    local content = result.content
    if type(content) == "string" then
        local trimmed = vim.trim(content)
        return trimmed ~= "" and trimmed or nil
    end
    if type(content) ~= "table" then
        return nil
    end
    local parts = {}
    for _, block in ipairs(content) do
        if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
            parts[#parts + 1] = block.text
        elseif type(block) == "string" then
            parts[#parts + 1] = block
        end
    end
    if #parts > 0 then
        return vim.trim(table.concat(parts, "\n"))
    end
    return nil
end

--- Status prefixes that extensions can embed in blocked-tool result text.
--- When a tool_call handler returns { block: true, reason: "[prefix] ..." },
--- the prefix determines the display status and is stripped from output.
---
--- Convention:
---   [accepted] — tool was blocked but the action was applied (e.g. edit approved by user)
---   [rejected] — tool was intentionally refused (by user or by policy)
---   [aborted]  — tool was in-flight when the turn was aborted
---   (no prefix) — fall back to isError boolean
---@type table<string, "completed"|"rejected"|"aborted">
local STATUS_PREFIXES = {
    ["[accepted]"] = "completed",
    ["[rejected]"] = "rejected",
    ["[aborted]"] = "aborted",
}

--- Strip a recognized status prefix from text.
---@param text string?
---@return string?
local function strip_status_prefix(text)
    if not text then
        return nil
    end
    for prefix, _ in pairs(STATUS_PREFIXES) do
        if text:sub(1, #prefix) == prefix then
            local rest = vim.trim(text:sub(#prefix + 1))
            return rest ~= "" and rest or nil
        end
    end
    return text
end

--- Extract display-ready text from a tool result (status prefix stripped).
---@param result? table
---@return string?
local function extract_result_text(result)
    return strip_status_prefix(extract_result_text_raw(result))
end

--- Resolve display status from a tool result.
--- Extensions can embed [accepted] or [rejected] prefixes in blocked-tool
--- reason text to communicate richer status than the binary isError flag.
---@param result? table
---@param is_error? boolean
---@return "completed"|"error"|"rejected"|"aborted"
function M.resolve_status(result, is_error)
    if not is_error then
        return "completed"
    end
    local text = extract_result_text_raw(result)
    if text then
        for prefix, status in pairs(STATUS_PREFIXES) do
            if text:sub(1, #prefix) == prefix then
                return status
            end
        end
    end
    return "error"
end

---@param history pi.ChatHistory
---@param row integer 0-indexed
---@param glyph string indent prefix ("  ")
function M.set_border(history, row, glyph)
    vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), row, 0, {
        virt_text = { { glyph } },
        virt_text_pos = "inline",
        hl_mode = "combine",
        line_hl_group = "PiToolBody",
    })
end

--- Paint a line with the tool-container background (no indent glyph).
---
--- Body lines get their background from set_border(); the header and footer
--- lines carry no indent glyph but must share the same background so a block
--- reads as one continuous container from header top to footer bottom.
---@param history pi.ChatHistory
---@param row integer 0-indexed
function M.set_line_bg(history, row)
    vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), row, 0, {
        line_hl_group = "PiToolBody",
    })
end

---@param history pi.ChatHistory
---@param text string
---@param hl_group? string
---@param insert_at? integer  when set, insert at this row instead of appending
---@return integer? next_insert_at  advanced insertion cursor (nil when appending)
local function render_body_line(history, text, hl_group, insert_at)
    text = M.flatten_line(text)
    local start
    if insert_at then
        start, insert_at = history:_insert_lines(insert_at, { text })
    else
        start = history:_append_lines({ text })
    end
    M.set_border(history, start, M.GLYPHS.INDENT)
    if #text > 0 then
        vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), start, 0, {
            end_col = #text,
            hl_group = hl_group or "PiToolCall",
        })
    end
    return insert_at
end

--- Like render_body_line(), but newlines only: runs of spaces survive.
---
--- codemode sections carry indentation that *means* something (pretty-printed
--- JSON, stack traces, TypeScript declarations), and flatten_line() collapses
--- every whitespace run, which renders them flush-left. Only the embedded
--- newlines have to go — one buffer row per display row.
---@param history pi.ChatHistory
---@param text string
---@param hl_group? string
---@param insert_at? integer  when set, insert at this row instead of appending
---@return integer? next_insert_at  advanced insertion cursor (nil when appending)
local function render_code_row(history, text, hl_group, insert_at)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    local raw = (text:gsub("[\r\n]+", " "))
    -- Lex raw SGR into spans and write only the escape-free text, like
    -- render_output(). The base highlight stays below Ansi.PRIORITY (300) so
    -- the colour spans remain visible on top of it.
    local items = Ansi.scan({ raw })
    local line = items[1].text
    local start
    if insert_at then
        start, insert_at = history:_insert_lines(insert_at, { line })
    else
        start = history:_append_lines({ line })
    end
    M.set_border(history, start, M.GLYPHS.INDENT)
    if #line > 0 then
        local mark = {
            end_col = #line,
            hl_group = hl_group or "PiToolCall",
        }
        if items[1].styled then
            mark.priority = 200
        end
        vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), start, 0, mark)
    end
    Ansi.apply(history:buf(), history:ns(), start, items)
    return insert_at
end

--- Paint border + highlight spans for one dispatch status row: the whole row
--- in PiToolCall, with the state mark overriding in its own group.
---@param history pi.ChatHistory
---@param row integer 0-indexed
---@param spec pi.DispatchRow
---@param text string flattened line text
---@param mark_start integer byte col where the mark starts in `text`
local function paint_dispatch_row(history, row, spec, text, mark_start)
    M.set_border(history, row, M.GLYPHS.INDENT)
    if text == "" then
        return
    end
    local buf = history:buf()
    local ns_id = history:ns()
    ---@param from integer byte col (inclusive)
    ---@param to integer byte col (exclusive)
    ---@param group string
    local function span(from, to, group)
        if to > from then
            vim.api.nvim_buf_set_extmark(buf, ns_id, row, from, { end_col = to, hl_group = group })
        end
    end
    if spec.mark ~= "" and spec.mark_hl then
        local mstart = math.min(mark_start, #text)
        local mend = math.min(mstart + #spec.mark, #text)
        span(0, mstart, "PiToolCall")
        span(mstart, mend, spec.mark_hl)
        span(mend, #text, "PiToolCall")
    else
        span(0, #text, "PiToolCall")
    end
end

--- Shorten a file path for display: the workspace prefix is stripped so tool
--- blocks show `apps/web/src/Foo.vue` instead of the model's absolute path.
--- Lossless (see `pi.path`), so the rendered text still resolves against the
--- session cwd for `gf`.
---@param history pi.ChatHistory
---@param path string
---@return string
local function display_path(history, path)
    return Path.display(path, { base = history and history._cwd })
end

--- Shorten a *directory* argument for display (`grep`/`find`/`ls` take a
--- `path`, not a file). An already-relative path is returned verbatim: it
--- carries no workspace prefix to strip, and rewriting it would turn the
--- ubiquitous `path: "."` into `~/proj` — `pi.path.display` maps the base
--- itself to the home-relative form rather than to `.`. An absolute path is
--- shortened like `read`/`edit`/`write` show theirs, with the workspace root
--- itself collapsing back to `.`.
---@param history pi.ChatHistory
---@param path string
---@return string
local function display_dir_path(history, path)
    if not Path.is_absolute(path) then
        return path
    end
    local base = (history and history._cwd) or vim.fn.getcwd()
    if Path.resolve(path, base) == Path.resolve(base, nil) then
        return "."
    end
    return display_path(history, path)
end

--- Priority for the builtin-engine treesitter captures over tool input code.
--- The flat PiToolCall span that covers the whole input line is written
--- without a priority, so it uses Neovim's default of 4096; a lower number
--- would be completely invisible. 4100 wins for the captures only.
local CODE_SYNTAX_PRIORITY = 4100

--- Treesitter-highlight freshly rendered code input under the builtin engine.
--- Declared ahead of render_input(), defined after ts_highlights() which it uses.
---@type fun(history: pi.ChatHistory, start_row: integer, lines: string[], lang: string?)
local apply_code_syntax

--- Render input lines, wrapping in a fenced code block when render-markdown
--- is active so that shell comments (#) and other markdown-significant syntax
--- in tool input are not misparsed as headings, lists, etc.
---@param history pi.ChatHistory
---@param lines string[]  raw input lines (already split)
---@param lang? string  language hint for the code fence (e.g. "bash")
---@param insert_at? integer  when set, insert at this row instead of appending
---@return integer? next_insert_at  advanced insertion cursor (nil when appending)
local function render_input(history, lines, lang, insert_at)
    -- Sanitize before both the buffer write and the extmark math: `end_col = #line`
    -- below must describe the line that is actually in the buffer.
    local clean_lines = {}
    for i, line in ipairs(lines) do
        clean_lines[i] = M.sanitize_text(line)
    end
    lines = clean_lines
    local fenced = lines
    if Render.engine() == "render-markdown" then
        local max_run = 0
        for _, line in ipairs(lines) do
            local run = line:match("^(`+)")
            if run and #run > max_run then
                max_run = #run
            end
        end
        local fence = string.rep("`", math.max(max_run + 1, 3))
        fenced = { fence .. (lang or "") }
        vim.list_extend(fenced, lines)
        fenced[#fenced + 1] = fence
    end

    local start
    if insert_at then
        start, insert_at = history:_insert_lines(insert_at, fenced)
    else
        start = history:_append_lines(fenced)
    end
    for i = 0, #fenced - 1 do
        M.set_border(history, start + i, M.GLYPHS.INDENT)
        local line = fenced[i + 1] or ""
        if #line > 0 then
            vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), start + i, 0, {
                end_col = #line,
                hl_group = "PiToolCall",
            })
        end
    end
    -- render-markdown colours fenced code itself; the builtin engine gets no
    -- syntax highlighting from the fence, so paint it here.
    apply_code_syntax(history, start, lines, lang)
    return insert_at
end

---@param history pi.ChatHistory
---@param text string
---@param insert_at? integer  when set, insert at this row instead of appending
---@param lang? string  language hint for the code fence (e.g. "bash")
---@return integer? next_insert_at  advanced insertion cursor (nil when appending)
local function render_output(history, text, insert_at, lang)
    local sep_row
    if insert_at then
        sep_row, insert_at = history:_insert_lines(insert_at, { "" })
    else
        sep_row = history:_append_lines({ "" })
    end
    M.set_border(history, sep_row, M.GLYPHS.INDENT)
    -- Lex the raw text first: SGR spans become extmark highlights while every
    -- line written to the buffer is escape-free (see ui/chat/ansi.lua).
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    local items = Ansi.scan(vim.split(text, "\n", { plain = true }))
    local output_lines = {}
    for i, item in ipairs(items) do
        output_lines[i] = item.text
    end

    local auto_closed = false
    -- Row shift between an item and its buffer row, when a fence is prepended.
    local row_offset = 0

    if Render.engine() == "render-markdown" then
        -- Wrap output in a fenced code block so render-markdown.nvim treats
        -- it as literal code (prevents "# comment" → heading, etc.).
        -- Fence nesting: pick a fence one backtick longer than the longest
        -- backtick run at the start of any output line (minimum 3).
        local max_run = 0
        for _, line in ipairs(output_lines) do
            local run = line:match("^(`+)")
            if run and #run > max_run then
                max_run = #run
            end
        end
        local fence = string.rep("`", math.max(max_run + 1, 3))
        table.insert(output_lines, 1, fence .. (lang or ""))
        row_offset = 1
        output_lines[#output_lines + 1] = fence
    else
        -- Builtin engine: treesitter PARSES ``` as fence delimiters regardless
        -- of conceallevel.  To prevent an unclosed fence from leaking
        -- code-block styling into the content below, count fence lines and
        -- auto-close if odd — same approach used for user messages in
        -- history.lua.
        local fences = 0
        for _, line in ipairs(output_lines) do
            if line:match("^```") then
                fences = fences + 1
            end
        end
        if fences % 2 == 1 then
            output_lines[#output_lines + 1] = "```"
            auto_closed = true
        end
    end
    local start
    if insert_at then
        start, insert_at = history:_insert_lines(insert_at, output_lines)
    else
        start = history:_append_lines(output_lines)
    end
    for i = 0, #output_lines - 1 do
        M.set_border(history, start + i, M.GLYPHS.INDENT)
        local line = output_lines[i + 1] or ""
        if #line > 0 then
            vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), start + i, 0, {
                end_col = #line,
                hl_group = "PiToolOutput",
                priority = 200,
            })
        end
    end
    Ansi.apply(history:buf(), history:ns(), start, items, { row_offset = row_offset })
    if auto_closed then
        local close_row = start + #output_lines - 1
        vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), close_row, 3, {
            virt_text = { { " ← auto-closed", "PiWarning" } },
            virt_text_pos = "inline",
        })
    end
    return insert_at
end

--- Parse treesitter highlights for a source string.
---@param text string  source code
---@param lang string  treesitter language
---@return table<integer, {sc: integer, ec: integer, hl: string}[]>  0-based line → highlights
local function ts_highlights(text, lang)
    local result = {}
    local ok, parser = pcall(vim.treesitter.get_string_parser, text, lang)
    if not ok or not parser then
        return result
    end
    local trees = parser:parse()
    if not trees or #trees == 0 then
        return result
    end
    local query = vim.treesitter.query.get(lang, "highlights")
    if not query then
        return result
    end
    for id, node in query:iter_captures(trees[1]:root(), text) do
        local hl = "@" .. query.captures[id] .. "." .. lang
        local sr, sc, er, ec = node:range()
        for row = sr, er do
            result[row] = result[row] or {}
            local s = (row == sr) and sc or 0
            local e = (row == er) and ec or nil
            result[row][#result[row] + 1] = { sc = s, ec = e, hl = hl }
        end
    end
    return result
end

--- Apply builtin-engine treesitter syntax highlighting to a rendered code
--- input block (codemode's JavaScript, bash's shell). ts_highlights() returns
--- an empty map when the parser or the highlight query is unavailable, so a
--- Neovim without the language installed silently renders flat text.
---@param history pi.ChatHistory
---@param start_row integer 0-indexed buffer row of the first code line
---@param lines string[] raw code lines (unfenced)
---@param lang? string treesitter language
apply_code_syntax = function(history, start_row, lines, lang)
    -- The render-markdown fence already gives the code block a background and
    -- its own highlights; adding ts extmarks there duplicates them.
    if Render.engine() == "render-markdown" then
        return
    end
    if type(lang) ~= "string" or lang == "" or #lines == 0 then
        return
    end
    local hl_map = ts_highlights(table.concat(lines, "\n"), lang)
    for row0, hls in pairs(hl_map) do
        local row = start_row + row0
        for _, h in ipairs(hls) do
            -- A capture may reference a row past the rendered lines when the
            -- buffer insertion shifted (defensive: pcall keeps it silent).
            -- Priority must beat the flat PiToolCall span render_body_line()
            -- paints over the whole line: extmarks default to priority 4096,
            -- so a lower number is simply invisible. 4100 wins without
            -- touching the container's own highlight.
            pcall(vim.api.nvim_buf_set_extmark, history:buf(), history:ns(), row, h.sc, {
                end_col = h.ec,
                hl_group = h.hl,
                priority = CODE_SYNTAX_PRIORITY,
            })
        end
    end
end

--- Apply treesitter syntax highlights to rendered diff lines.
---@param buf integer
---@param ns integer
---@param rendered table[]
---@param start_row integer  0-indexed row of first code fence
---@param old_hl table  highlights from ts_highlights(old_text)
---@param new_hl table  highlights from ts_highlights(new_text)
local function apply_diff_syntax(buf, ns, rendered, start_row, old_hl, new_hl)
    for i, r in ipairs(rendered) do
        local src_hl = r.src_kind == "new" and new_hl or old_hl
        local line_hls = src_hl[r.src_line] or {}
        local row = start_row + i - 1
        for _, h in ipairs(line_hls) do
            local sc = r.prefix_len + h.sc
            local ec = h.ec and (r.prefix_len + h.ec) or nil
            vim.api.nvim_buf_set_extmark(buf, ns, row, sc, {
                end_col = ec,
                hl_group = h.hl,
                priority = 300, -- above diff background
            })
        end
    end
end

---@param history pi.ChatHistory
---@param old_text string
---@param new_text string
---@param line_offset? integer  added to line numbers (0-based file offset)
---@param path? string  file path for syntax highlighting
---@param insert_at? integer  when set, insert at this row instead of appending
---@return integer? next_insert_at  advanced insertion cursor (nil when appending)
local function render_diff(history, old_text, new_text, line_offset, path, insert_at)
    old_text = M.sanitize_text(old_text)
    new_text = M.sanitize_text(new_text)
    line_offset = line_offset or 0
    -- Ensure trailing newlines for vim.diff
    if not old_text:find("\n$") then
        old_text = old_text .. "\n"
    end
    if not new_text:find("\n$") then
        new_text = new_text .. "\n"
    end
    local diff_text = vim.diff(old_text, new_text)
    if not diff_text or diff_text == "" then
        return insert_at
    end

    -- Parse unified diff: collect content lines with line numbers, highlight type, and source mapping
    ---@type { text: string, hl: string?, sign: ("+"|"-")?, src_kind: "old"|"new", src_line: integer, prefix_len: integer }[]
    local rendered = {}
    local old_ln, new_ln
    local old_idx, new_idx -- 0-based indices into old_text/new_text
    for line in diff_text:gmatch("[^\n]*") do
        local c = line:sub(1, 1)
        if line:match("^@@") then
            local os, ns = line:match("^@@ %-(%d+),?%d* %+(%d+),?%d* @@")
            old_idx = tonumber(os) - 1
            new_idx = tonumber(ns) - 1
            old_ln = tonumber(os) + line_offset
            new_ln = tonumber(ns) + line_offset
        elseif c == "-" and old_ln then
            local prefix = string.format("%4d - ", old_ln)
            rendered[#rendered + 1] = {
                text = prefix .. line:sub(2),
                hl = "PiDiffDelete",
                sign = "-",
                src_kind = "old",
                src_line = old_idx,
                prefix_len = #prefix,
            }
            old_ln = old_ln + 1
            old_idx = old_idx + 1
        elseif c == "+" and new_ln then
            local prefix = string.format("%4d + ", new_ln)
            rendered[#rendered + 1] = {
                text = prefix .. line:sub(2),
                hl = "PiDiffAdd",
                sign = "+",
                src_kind = "new",
                src_line = new_idx,
                prefix_len = #prefix,
            }
            new_ln = new_ln + 1
            new_idx = new_idx + 1
        elseif c == " " and old_ln then
            local prefix = string.format("%4d   ", old_ln)
            rendered[#rendered + 1] = {
                text = prefix .. line:sub(2),
                src_kind = "old",
                src_line = old_idx,
                prefix_len = #prefix,
            }
            old_ln = old_ln + 1
            new_ln = (new_ln or 0) + 1
            old_idx = (old_idx or 0) + 1
            new_idx = (new_idx or 0) + 1
        end
    end
    if #rendered == 0 then
        return insert_at
    end

    local sep_row
    if insert_at then
        sep_row, insert_at = history:_insert_lines(insert_at, { "" })
    else
        sep_row = history:_append_lines({ "" })
    end
    M.set_border(history, sep_row, M.GLYPHS.INDENT)
    local lines = {}
    for _, r in ipairs(rendered) do
        lines[#lines + 1] = r.text
    end

    local start
    if insert_at then
        start, insert_at = history:_insert_lines(insert_at, lines)
    else
        start = history:_append_lines(lines)
    end
    for i = 0, #lines - 1 do
        M.set_border(history, start + i, M.GLYPHS.INDENT)
    end

    -- Apply full-line background highlights and line number styling
    -- hl_group + hl_eol extends to window edge; end_row = row+1 makes it "multiline" (required for hl_eol)
    -- Border virt_text uses hl_mode="replace" so it ignores the hl_group background
    for i, r in ipairs(rendered) do
        local row = start + i - 1
        -- Diff background
        if r.hl then
            vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), row, 0, {
                end_row = row + 1,
                hl_group = r.hl,
                hl_eol = true,
            })
        end
        -- Line number + sign prefix in comment color
        vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), row, 0, {
            end_col = r.prefix_len,
            hl_group = "PiDiffLineNr",
            priority = 300,
        })
        -- The +/- sign itself carries the diff semantic color so additions and
        -- deletions can be located by hue at a glance. The sign is always the
        -- char two before the prefix end (format "%4d X "), independent of the
        -- line-number width.
        if r.sign then
            local sign_col = r.prefix_len - 2
            vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), row, sign_col, {
                end_col = sign_col + 1,
                hl_group = r.sign == "+" and "PiDiffAddSign" or "PiDiffDeleteSign",
                priority = 310,
            })
        end
    end

    -- Apply treesitter syntax highlights
    if path then
        local ft = vim.filetype.match({ filename = path })
        if ft then
            local lang = vim.treesitter.language.get_lang(ft) or ft
            local lok = pcall(vim.treesitter.language.inspect, lang)
            if lok then
                local old_hl = ts_highlights(old_text, lang)
                local new_hl = ts_highlights(new_text, lang)
                apply_diff_syntax(history:buf(), history:ns(), rendered, start, old_hl, new_hl)
            end
        end
    end
    return insert_at
end

--- Longest prefix of `line` fitting in `width` display cells.
---@param line string
---@param width integer
---@return string
local function cut_prefix(line, width)
    local chars = vim.fn.strchars(line)
    local used = 0
    local n = 0
    while n < chars do
        local w = vim.fn.strdisplaywidth(vim.fn.strcharpart(line, n, 1))
        if used + w > width then
            break
        end
        used = used + w
        n = n + 1
    end
    return vim.fn.strcharpart(line, 0, n)
end

--- Longest suffix of `line` fitting in `width` display cells.
---@param line string
---@param width integer
---@return string
local function cut_suffix(line, width)
    local chars = vim.fn.strchars(line)
    local used = 0
    local n = 0
    while n < chars do
        local w = vim.fn.strdisplaywidth(vim.fn.strcharpart(line, chars - n - 1, 1))
        if used + w > width then
            break
        end
        used = used + w
        n = n + 1
    end
    return vim.fn.strcharpart(line, chars - n, n)
end

--- Truncate a line to max_width, eliding the middle with "…".
---
--- The tail keeps a larger share than the head: collapsed lines are summaries,
--- and what a reader looks for sits at the end — the file name of a path, the
--- end of a command. Cutting only the right edge (the old behaviour) left
--- `…/resource-center/report-me…`, i.e. exactly the information-free part.
---@param line string
---@param max_width integer
---@return string
function M.truncate_line(line, max_width)
    line = M.sanitize_text(line)
    if max_width <= 0 or vim.fn.strdisplaywidth(line) <= max_width then
        return line
    end
    local budget = max_width - 1 -- leave room for …
    local tail_width = math.min(math.max(math.floor(budget * 0.6), 12), budget)
    local head_width = budget - tail_width
    return cut_prefix(line, head_width) .. "…" .. cut_suffix(line, tail_width)
end

local truncate_line = M.truncate_line

--- Length of the code fence left open at the end of `lines`, or nil when every
--- fence is closed.
---
--- Markdown closes a fence opened with N backticks only on a row carrying at
--- least N backticks, so a ``` row inside a ```` block is content, not a fence.
--- Counting fence rows alone mis-reads that nesting and would "close" an
--- already balanced block, adding a fresh unmatched opener.
---@param lines string[]
---@return integer? fence_len backtick run of the unclosed fence
local function open_fence_length(lines)
    local open = nil ---@type integer?
    for _, line in ipairs(lines) do
        local ticks = line:match("^%s*(`+)")
        -- Markdown only recognises a fence from three backticks up; a line
        -- that merely starts with one or two is ordinary text.
        if ticks and #ticks >= 3 then
            if not open then
                open = #ticks
            elseif #ticks >= open then
                open = nil
            end
        end
    end
    return open
end

--- Build a structured collapsed view for a tool block.
--- Input: ≤ input_visible as-is, otherwise first input_visible line(s) + "+N lines".
--- Separator + output hidden entirely when output_visible = 0.
--- Output: ≤ output_visible as-is, otherwise "…N lines" + last output_visible line(s).
--- Lines longer than max_width are elided in the middle with "…".
---@param input_lines string[]
---@param output_lines string[] actual output (no separator/code fences)
---@param has_output boolean
---@param input_visible integer
---@param output_visible integer
---@param max_width? integer  truncate lines wider than this (0 = no limit)
---@return string[] lines
---@return string[] specs  parallel array: "input"|"summary"|"separator"|"output"
function M.build_collapsed_view(input_lines, output_lines, has_output, input_visible, output_visible, max_width)
    local lines, specs = {}, {}
    max_width = max_width or 0

    local function add(line, spec)
        line = M.sanitize_text(line)
        lines[#lines + 1] = max_width > 0 and truncate_line(line, max_width) or line
        specs[#specs + 1] = spec
    end

    -- Input: the visible lines first, the elision summary after them. The
    -- summary counts the lines it stands for, so printing it above the line it
    -- summarises reads as a header for nothing.
    local visible_input = {}
    local elided_input = 0
    if #input_lines <= input_visible then
        for _, l in ipairs(input_lines) do
            visible_input[#visible_input + 1] = l
        end
    else
        for i = 1, input_visible do
            visible_input[#visible_input + 1] = input_lines[i]
        end
        elided_input = #input_lines - input_visible
    end

    -- When render-markdown is active, wrap visible input in a code fence
    -- to prevent markdown parsing (e.g. shell comments → headings).
    if Render.engine() == "render-markdown" and #visible_input > 0 then
        local max_run = 0
        for _, line in ipairs(visible_input) do
            local run = line:match("^(`+)")
            if run and #run > max_run then
                max_run = #run
            end
        end
        local fence = string.rep("`", math.max(max_run + 1, 3))
        add(fence, "input")
        for _, l in ipairs(visible_input) do
            add(l, "input")
        end
        add(fence, "input")
    else
        for _, l in ipairs(visible_input) do
            add(l, "input")
        end
    end

    -- The input elision summary goes *under* the input rows it stands for (it
    -- used to be emitted first, as if it were a header above them).
    if elided_input > 0 then
        lines[#lines + 1] = " +" .. elided_input .. " lines"
        specs[#specs + 1] = "summary"
    end

    -- Separator + Output (hidden entirely when output_visible = 0)
    if has_output and output_visible > 0 then
        lines[#lines + 1] = ""
        specs[#specs + 1] = "separator"

        -- Collect visible output lines
        local visible_output = {}
        if #output_lines <= output_visible then
            for _, l in ipairs(output_lines) do
                visible_output[#visible_output + 1] = l
            end
        elseif #output_lines > 0 then
            lines[#lines + 1] = "…" .. (#output_lines - output_visible) .. " lines"
            specs[#specs + 1] = "summary"
            for i = #output_lines - output_visible + 1, #output_lines do
                visible_output[#visible_output + 1] = output_lines[i]
            end
        end

        -- When render-markdown is active, wrap visible output in a code fence
        -- to prevent markdown parsing (e.g. setext headings from === lines).
        if Render.engine() == "render-markdown" and #visible_output > 0 then
            local max_run = 0
            for _, line in ipairs(visible_output) do
                local run = line:match("^(`+)")
                if run and #run > max_run then
                    max_run = #run
                end
            end
            local fence = string.rep("`", math.max(max_run + 1, 3))
            add(fence, "output")
            for _, l in ipairs(visible_output) do
                add(l, "output")
            end
            add(fence, "output")
        else
            for _, l in ipairs(visible_output) do
                add(l, "output")
            end
        end
    end

    -- Close a fence the visible window left open. The input/output slots can
    -- cut a fenced block in half: collapsing to the last rows of a codemode or
    -- bash output whose tail is a ```snippet``` keeps only its closing fence.
    -- An unmatched ``` opens a code block that swallows the footer and every
    -- later message, so close it explicitly. Engine-independent — the builtin
    -- engine's treesitter markdown parses fences too.
    local open_fence = open_fence_length(lines)
    if open_fence then
        lines[#lines + 1] = string.rep("`", open_fence)
        specs[#specs + 1] = "output"
    end

    return lines, specs
end

--- Apply border and highlight extmarks to collapsed lines.
---@param history pi.ChatHistory
---@param base_row integer 0-indexed first row
---@param specs string[] parallel array of line types
---@param lines string[]
function M.apply_collapsed_extmarks(history, base_row, specs, lines)
    local hl_map = { input = "PiToolCall", summary = "PiToolCollapsed", output = "PiToolOutput" }
    for i, spec in ipairs(specs) do
        local row = base_row + i - 1
        M.set_border(history, row, M.GLYPHS.INDENT)
        local hl = hl_map[spec]
        if hl and #lines[i] > 0 then
            vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), row, 0, {
                end_col = #lines[i],
                hl_group = hl,
            })
        end
    end
end

---@class pi.AnsiMark
---@field row integer 0-indexed row relative to the region's first line
---@field col integer
---@field end_col integer
---@field hl_group string

--- Map ANSI span marks from a tool block's expanded rows onto its collapsed rows.
---
--- A collapsed block is a *duplicate* of the expanded tail: the last N output
--- lines are copied verbatim (that is what `build_collapsed_view` emits). Their
--- SGR colour spans live as extmarks on the expanded rows, so walking both
--- lists bottom-up and matching row text copies the marks across without
--- re-lexing anything — and without depending on where fences or elision
--- summary rows end up.
---@param collapsed string[]
---@param specs string[] parallel line-kind array for `collapsed`
---@param source_lines string[] expanded inner lines (marks are relative to this)
---@param marks pi.AnsiMark[] captured span marks
---@return pi.AnsiMark[] mapped marks, rows relative to `collapsed`
function M.map_collapsed_ansi(collapsed, specs, source_lines, marks)
    local out = {}
    if #marks == 0 or #source_lines == 0 then
        return out
    end
    local by_row = {}
    for _, m in ipairs(marks) do
        by_row[m.row] = by_row[m.row] or {}
        table.insert(by_row[m.row], m)
    end
    local cursor = #source_lines
    for i = #collapsed, 1, -1 do
        if specs[i] == "output" and collapsed[i] ~= "" then
            local j = cursor
            while j >= 1 and source_lines[j] ~= collapsed[i] do
                j = j - 1
            end
            if j < 1 then
                break
            end
            cursor = j - 1
            for _, m in ipairs(by_row[j - 1] or {}) do
                out[#out + 1] = {
                    row = i - 1,
                    col = m.col,
                    end_col = m.end_col,
                    hl_group = m.hl_group,
                }
            end
        end
    end
    return out
end

--- Extract input lines and actual output lines from a tool block's inner range.
---@param history pi.ChatHistory
---@param block pi.ToolBlock
---@return string[] input_lines
---@return string[] output_lines  (actual content, no separator/code fences)
---@return boolean has_output
function M.extract_tool_sections(history, block)
    local buf = history:buf()
    local ns_id = history:ns()
    local header_row = vim.api.nvim_buf_get_extmark_by_id(buf, ns_id, block.icon_extmark, {})[1]
    local footer_row = vim.api.nvim_buf_get_extmark_by_id(buf, ns_id, block.end_extmark, {})[1]
    if not header_row or not footer_row then
        -- The block's header/footer anchors are gone (e.g. a collapse cleared
        -- the namespace): there is no valid inner range to read.
        return {}, {}, false
    end
    local has_output = block.output_extmark ~= nil

    local input_end = footer_row
    if has_output then
        input_end = vim.api.nvim_buf_get_extmark_by_id(buf, ns_id, block.output_extmark, {})[1] or footer_row
    end
    local input_lines = vim.api.nvim_buf_get_lines(buf, header_row + 1, input_end, false)

    -- When the render-markdown engine is active, render_input() wraps tool
    -- input in a fenced code block (```lang / ```).  Strip these display-only
    -- fence artifacts so the collapsed view sees the raw input lines.
    if Render.engine() == "render-markdown" and #input_lines >= 2 then
        local first = input_lines[1]
        local last = input_lines[#input_lines]
        if first:match("^`%`%`") and last:match("^`%`%`+$") and not last:match("[^`]") then
            table.remove(input_lines, 1)
            table.remove(input_lines)
        end
    end

    local output_lines = {}
    if has_output then
        local output_row = vim.api.nvim_buf_get_extmark_by_id(buf, ns_id, block.output_extmark, {})[1] or footer_row
        -- Output section: separator, actual lines...
        local content_start = output_row + 1 -- skip separator
        if content_start < footer_row then
            output_lines = vim.api.nvim_buf_get_lines(buf, content_start, footer_row, false)
        end
    end

    -- When the render-markdown engine is active, render_output() wraps tool
    -- output in a fenced code block (```lang / ```).  These fence lines are
    -- display-only artifacts — they must not be counted as real output when
    -- building the collapsed view, otherwise the closing fence leaks into the
    -- collapsed summary as an orphan ``` that render-markdown misparses as a
    -- new code-block start, bleeding its background colour into surrounding
    -- lines (inline tools, headers, etc.).
    if Render.engine() == "render-markdown" and #output_lines >= 2 then
        local first = output_lines[1]
        local last = output_lines[#output_lines]
        if first:match("^`%`%`") and last:match("^`%`%`+$") and not last:match("[^`]") then
            -- Strip opening fence (```lang) and closing fence (```)
            table.remove(output_lines, 1) -- opening fence
            table.remove(output_lines) -- closing fence (last element)
        end
    end

    return input_lines, output_lines, has_output
end

--- Check whether a tool block should be collapsed based on renderer thresholds
--- or line width exceeding max_width.
---@param input_lines string[]
---@param output_lines string[]
---@param input_visible integer
---@param output_visible integer
---@param max_width? integer
---@return boolean
function M.should_collapse(input_lines, output_lines, input_visible, output_visible, max_width)
    if #input_lines > input_visible or #output_lines > output_visible then
        return true
    end
    if max_width and max_width > 0 then
        for _, line in ipairs(input_lines) do
            if vim.fn.strdisplaywidth(M.sanitize_text(line)) > max_width then
                return true
            end
        end
        for _, line in ipairs(output_lines) do
            if vim.fn.strdisplaywidth(M.sanitize_text(line)) > max_width then
                return true
            end
        end
    end
    return false
end

--- Renderers ---

--- Shared on_end for tools whose output is plain result text: render the
--- extracted result text as output. Same behavior as default_renderer.on_end.
---@param history pi.ChatHistory
---@param result table?
---@param insert_at integer?
---@return integer?
local function render_result_output(history, _, result, _, insert_at)
    local text = extract_result_text(result)
    if text and text ~= "" then
        insert_at = render_output(history, text, insert_at)
    end
    return insert_at
end

---@class pi.ToolRenderer
---@field on_start? fun(history: pi.ChatHistory, args: table?)
---@field on_end? fun(history: pi.ChatHistory, args: table?, result: table?, is_error: boolean?, insert_at: integer?): integer?
--- Live rows for a still-running tool, derived from a `tool_execution_update` message instead of
--- its streamed text. The returned lines MUST start with the empty separator row the live-update
--- region expects (the painter skips `lines[1]` and colours `lines[2..n]` as `PiToolOutput`).
--- Return nil to fall back to the streamed-text path (the default when a tool streams
--- `partialResult.content` text).
---@field on_update? fun(history: pi.ChatHistory, args: table?, msg: table?): string[]?
---@field input_visible? integer  lines to show when collapsed (default: show all)
---@field output_visible? integer lines to show when collapsed (default: show all)
---@field always_expanded? boolean  never auto-collapse: no line-count threshold and no window-width elision
---@field inline? boolean|fun(args: table?): boolean  render as a single line (no header/footer)
---@field display_name? fun(args: table?): string?  user-facing tool label (defaults to RPC tool name)
---@field row_detail? fun(args: table?, base: string?): string?  buffer-free one-line core-parameter detail for grouped rows (nil -> inline_text/fallback)
---@field inline_text? fun(history: pi.ChatHistory, args: table?): string?  text to show after tool name
---@field inline_result_text? fun(args: table?, result: table?, is_error: boolean?): string?  detail to render instead of `inline_text`'s once the result is known (rewrites the inline row's detail when it differs)
---@field inline_status? fun(result: table?, is_error: boolean?): string?  extra text next to status icon

--- Rows kept by codemode's live call list while the script runs (the most
--- recent ones — a long-running script would otherwise scroll away).
local CODEMODE_LIVE_CALLS = 8

--- Live rows for a running codemode script: the nested calls it has made so
--- far. pi publishes `onUpdate({ content = {}, details = snapshot() })`, so a
--- live `tool_execution_update` for codemode carries the call records and no
--- text at all — without this hook the block stays empty until the script ends.
---
--- Returns nil when the script has not called a tool yet (or the message is not
--- a codemode update), so the caller falls back to the streamed-text path and
--- nothing extra is shown.
---@param msg table? raw `tool_execution_update` message
---@return string[]? lines rows starting with the empty separator row the live-update region expects
local function codemode_live_rows(msg)
    local partial = msg and msg.partialResult
    if type(partial) ~= "table" then
        return nil
    end
    -- parse() already normalizes whatever call record shape the message uses
    -- (`details.calls`, `details.nestedCalls.calls`, `partialResult.nestedCalls.calls`)
    -- and returns nil when a record carries neither text nor calls.
    local parsed = CodemodeToolUi.parse({
        content = type(partial.content) == "table" and partial.content or {},
        details = partial.details,
        nestedCalls = partial.nestedCalls,
    })
    if not parsed or #parsed.calls == 0 then
        return nil
    end

    -- format_calls() elides the *tail*, which is wrong for a live view: the
    -- newest calls are the interesting ones. Slice the tail here instead and
    -- announce the elided head ourselves.
    local calls = parsed.calls
    local first = math.max(1, #calls - CODEMODE_LIVE_CALLS + 1)
    local tail = {} ---@type pi.CodemodeCall[]
    for i = first, #calls do
        tail[#tail + 1] = calls[i]
    end
    ---@type string[]
    local lines = { "" }
    if first > 1 then
        local earlier = first - 1
        lines[#lines + 1] = ("… %d earlier %s"):format(earlier, earlier == 1 and "call" or "calls")
    end
    ---@type pi.CodemodeOutput
    local snapshot = { calls = tail, calls_complete = true, sections = {}, failed = false, outputs = 0 }
    for _, row in ipairs(CodemodeToolUi.format_calls(snapshot)) do
        lines[#lines + 1] = row.text
    end
    return lines
end

--- Display width the command in a `wait_task` body row may take. A command is
--- an arbitrary shell string and the row has to stay scannable.
local WAIT_TASK_COMMAND_WIDTH = 80

--- Display width the `until` needle in a `wait_task` body row may take. The
--- needle is what the wait is *for*, so it has to be visible — but it is a
--- model-chosen literal that can be arbitrarily long.
local WAIT_TASK_UNTIL_WIDTH = 40

--- Human-readable label for a `wait_task` call: the command the task runs, then
--- the id.
---
--- The id alone (`bf4f98f`) says nothing about what is being waited on, and the
--- task that owns it may have been started many turns ago. The command comes
--- from the task registry, which the extension's `started` event populates — so
--- it is known for a block rendered live and for one replayed from a session
--- file (the custom message is in the transcript). A session resumed after pi
--- itself restarted has no registry record: then the bare id is all there is.
---@param task_id string
---@return string
local function wait_task_label(task_id)
    local task = Tasks.get(task_id)
    local command = task and task.command
    if type(command) ~= "string" then
        return task_id
    end
    command = M.flatten_line(command)
    if command == "" then
        return task_id
    end
    if vim.fn.strdisplaywidth(command) > WAIT_TASK_COMMAND_WIDTH then
        command = vim.fn.strcharpart(command, 0, WAIT_TASK_COMMAND_WIDTH - 1) .. "…"
    end
    return command .. " · " .. task_id
end

--- Core-parameter row details for grouped rendering: pure/buffer-free one-liners
--- (`args`, `base`) -> core detail string, or nil. Shared with `on_start` assembly
--- where the shape matches, so the two cannot drift.
---
--- `detail_dir_path` is the buffer-free counterpart of `display_dir_path`: a
--- relative path is verbatim, an absolute one is shortened against `base`
--- (left absolute when no base is known instead of guessing the process cwd).
---@param path string directory argument (already defaulted / optional-checked)
---@param base string?
---@return string
local function detail_dir_path(path, base)
    if not Path.is_absolute(path) then
        return path
    end
    if type(base) ~= "string" or vim.trim(base) == "" then
        return path
    end
    if Path.resolve(path, base) == Path.resolve(base, nil) then
        return "."
    end
    return Path.display(path, { base = base })
end

--- Truncate flattened `text` to `width` display columns with "…" (the
--- `WAIT_TASK_UNTIL_WIDTH` rule on_start uses for the wait needle).
---@param text string flattened
---@param width integer
---@return string
local function truncate_detail(text, width)
    if vim.fn.strdisplaywidth(text) > width then
        return vim.fn.strcharpart(text, 0, width - 1) .. "…"
    end
    return text
end

--- Flattened first non-empty line of `value`, or nil when there is none.
---@param value any
---@return string?
local function first_detail_line(value)
    if type(value) ~= "string" then
        return nil
    end
    for _, line in ipairs(vim.split(value, "\n", { plain = true })) do
        local flat = vim.trim(M.flatten_line(line))
        if flat ~= "" then
            return flat
        end
    end
    return nil
end

--- Non-empty string entries of an array argument, flattened and trimmed.
---@param value any expected `string[]`
---@return string[] items
local function detail_string_items(value)
    local items = {} ---@type string[]
    if type(value) ~= "table" then
        return items
    end
    for _, entry in ipairs(value) do
        if type(entry) == "string" then
            local flat = vim.trim(M.flatten_line(entry))
            if flat ~= "" then
                items[#items + 1] = flat
            end
        end
    end
    return items
end

--- `grep` core line: `/<pattern>/ in <path> [(<glob>)] [limit <n>]` (no limit
--- suffix when `limit` is absent; `on_start` appends the same suffixes).
---@param args table?
---@param base string?
---@return string?
local function grep_row_detail(args, base)
    if type(args) ~= "table" then
        return nil
    end
    if type(args.pattern) ~= "string" or vim.trim(args.pattern) == "" then
        return nil
    end
    local pattern = args.pattern
    local path = detail_dir_path(M.optional_arg(args.path) or ".", base)
    local line = string.format("/%s/ in %s", pattern, path)
    local glob = M.optional_arg(args.glob)
    if glob then
        line = line .. string.format(" (%s)", glob)
    end
    if args.limit ~= nil then
        line = line .. string.format(" limit %s", args.limit)
    end
    return line
end

--- `find`/`glob` core line: `<pattern> in <path> [(limit <n>)]`.
---@param args table?
---@param base string?
---@return string?
local function find_row_detail(args, base)
    if type(args) ~= "table" then
        return nil
    end
    if type(args.pattern) ~= "string" or vim.trim(args.pattern) == "" then
        return nil
    end
    local pattern = args.pattern
    local path = detail_dir_path(M.optional_arg(args.path) or ".", base)
    local line = string.format("%s in %s", pattern, path)
    if args.limit ~= nil then
        line = line .. string.format(" (limit %s)", args.limit)
    end
    return line
end

--- `ls` core line: `<path> [(limit <n>)]`, path defaulting to `.`.
---@param args table?
---@param base string?
---@return string?
local function ls_row_detail(args, base)
    if type(args) ~= "table" then
        return nil
    end
    local line = detail_dir_path(M.optional_arg(args.path) or ".", base)
    if args.limit ~= nil then
        line = line .. string.format(" (limit %s)", args.limit)
    end
    return line
end

--- `web_search` core line: the single query, or up to three queries joined
--- with " · " plus a `…(+N)` tail for the rest (mirrors `on_start`).
---@param args table?
---@return string?
local function web_search_row_detail(args)
    if type(args) ~= "table" then
        return nil
    end
    if type(args.query) == "string" and vim.trim(args.query) ~= "" then
        return vim.trim(M.flatten_line(args.query))
    end
    local queries = args.queries
    if type(queries) ~= "table" or #queries == 0 then
        return nil
    end
    local parts = {} ---@type string[]
    for i = 1, math.min(#queries, 3) do
        if type(queries[i]) == "string" and vim.trim(queries[i]) ~= "" then
            parts[#parts + 1] = vim.trim(M.flatten_line(queries[i]))
        end
    end
    if #parts == 0 then
        return nil
    end
    local line = table.concat(parts, " · ")
    if #queries > 3 then
        line = line .. " · …(+" .. (#queries - 3) .. ")"
    end
    return line
end

--- `fetch_content` core line: the single url, or the first non-empty entry of
--- `urls` plus a `…(+N)` tail counting the remaining non-empty entries.
---@param args table?
---@return string?
local function fetch_content_row_detail(args)
    if type(args) ~= "table" then
        return nil
    end
    if type(args.url) == "string" and vim.trim(args.url) ~= "" then
        return vim.trim(args.url)
    end
    local urls = detail_string_items(args.urls)
    if #urls == 0 then
        return nil
    end
    local line = urls[1]
    if #urls > 1 then
        line = line .. " · …(+" .. (#urls - 1) .. ")"
    end
    return line
end

--- `get_search_content` core line: the parts `on_start` joins with " · ".
---@param args table?
---@return string?
local function search_content_row_detail(args)
    if type(args) ~= "table" then
        return nil
    end
    local parts = {} ---@type string[]
    for _, key in ipairs({ "responseId", "query" }) do
        local value = M.optional_arg(args[key])
        if value then
            parts[#parts + 1] = value
        end
    end
    if type(args.queryIndex) == "number" then
        parts[#parts + 1] = "queryIndex " .. args.queryIndex
    end
    local url = M.optional_arg(args.url)
    if url then
        parts[#parts + 1] = url
    end
    if type(args.urlIndex) == "number" then
        parts[#parts + 1] = "urlIndex " .. args.urlIndex
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, " · ")
end

--- `wait_task` body line minus the timeout suffix: the task label plus the
--- quoted `until` needle, when present (shared with `on_start`).
---@param args table?
---@return string?
local function wait_task_row_detail(args)
    if type(args) ~= "table" or type(args.task_id) ~= "string" or vim.trim(args.task_id) == "" then
        return nil
    end
    local line = wait_task_label(args.task_id)
    local needle = M.optional_arg(args["until"])
    if needle then
        needle = truncate_detail(M.flatten_line(needle), WAIT_TASK_UNTIL_WIDTH)
        line = string.format('%s · until "%s"', line, needle)
    end
    return line
end

--- `stop_task` body line minus the grace/timeout suffix.
---@param args table?
---@return string?
local function stop_task_row_detail(args)
    if type(args) ~= "table" or type(args.task_id) ~= "string" or vim.trim(args.task_id) == "" then
        return nil
    end
    return wait_task_label(args.task_id)
end

--- Header status for a `wait_task` block: why the wait returned.
---
--- A deadline hit is not a failure (the process keeps running), so the header
--- says `still running` instead of leaving the block to be read as an error. A
--- clean exit stays silent — the result body already reports `exited with code
--- 0` — while a signal or a non-zero exit is what the reader scans the header
--- for.
---
--- A wait that passed `until` gets its own two badges: `matched` says the text
--- appeared (and the process is still running), `pattern not seen` says the
--- wait window closed without it. The second one matters because "still
--- running" alone does not tell the reader that what was being waited for
--- never happened.
---@param result table?
---@return string?
local function wait_task_status(result)
    local details = result and result.details
    if type(details) ~= "table" then
        return nil
    end
    if details.status == "matched" then
        return "matched"
    end
    if details.status == "still_running" then
        -- A deadline hit while watching for text: what did not happen is the
        -- point, and "still running" alone does not say the pattern never
        -- appeared.
        if M.optional_arg(details["until"]) then
            return "pattern not seen"
        end
        return "still running"
    end
    if details.status == "cancelled" then
        return "wait cancelled"
    end
    if details.status ~= "exited" then
        return nil
    end
    if type(details.signal) == "string" and details.signal ~= "" then
        return "signal " .. details.signal
    end
    if type(details.exitCode) == "number" and details.exitCode ~= 0 then
        return ("exit %d"):format(details.exitCode)
    end
    return nil
end

--- Header status for a `task_input` block.
---
--- A write that landed needs no badge: the body already says how many bytes went
--- in and shows what the task answered. What a reader must see at a glance is a
--- write that could not happen at all.
---@param result table?
---@return string?
local function task_input_status(result)
    local details = result and result.details
    if type(details) ~= "table" then
        return nil
    end
    if details.status == "no_stdin" then
        return "no stdin"
    end
    if details.status == "exited" then
        return "already exited"
    end
    return nil
end

--- Header status for a `stop_task` block.
---
--- A clean stop stays silent: the result body already says the task exited, and
--- a red badge on a stop the model asked for reads as a failure. What a reader
--- does need to see is an escalation (the task ignored SIGTERM and had to be
--- SIGKILLed) and a stop that did not take at all.
---@param result table?
---@return string?
local function stop_task_status(result)
    local details = result and result.details
    if type(details) ~= "table" then
        return nil
    end
    if details.status == "still_running" then
        return "still running"
    end
    if details.status == "cancelled" then
        return "stop cancelled"
    end
    if details.status == "already_exited" then
        return "already exited"
    end
    if details.escalated == true then
        return "killed"
    end
    return nil
end

--- Body rows for a `list_tasks` result: one line per task, named the way
--- `wait_task` names one — the command first, then the id — followed by the
--- state and the elapsed time.
---
--- The extension's model-facing text leads with the id on purpose (recovering an
--- id is the model's job), which is why a block used to read as a column of
--- `b3f2a1`-style ids with the commands trailing behind. The extension therefore
--- sends the same rows pre-split in `details.tasks`; a result that has no such
--- payload — an older session replayed from its transcript, or a blocked call —
--- keeps the text.
---@param result table?
---@return string[]?
local function list_tasks_rows(result)
    if type(result) ~= "table" then
        return nil
    end
    -- Replay keeps toolResult details on the message itself; live results
    -- nest them under `details`.
    local details = type(result.details) == "table" and result.details or result
    local tasks = details.tasks
    if type(tasks) ~= "table" or #tasks == 0 then
        return nil
    end
    ---@type string[]
    local rows = {}
    for _, task in ipairs(tasks) do
        if type(task) == "table" and type(task.id) == "string" and task.id ~= "" then
            ---@type string[]
            local parts = {}
            if type(task.command) == "string" then
                local command = M.flatten_line(task.command)
                if vim.fn.strdisplaywidth(command) > WAIT_TASK_COMMAND_WIDTH then
                    command = vim.fn.strcharpart(command, 0, WAIT_TASK_COMMAND_WIDTH - 1) .. "…"
                end
                if command ~= "" then
                    parts[#parts + 1] = command
                end
            end
            parts[#parts + 1] = task.id
            for _, field in ipairs({ task.state, task.elapsed }) do
                if type(field) == "string" and field ~= "" then
                    parts[#parts + 1] = M.flatten_line(field)
                end
            end
            rows[#rows + 1] = table.concat(parts, " · ")
        end
    end
    return #rows > 0 and rows or nil
end

--- Body of the `ask` tool block. The answers are the payload: the extension's
--- reply text only counts them (`answered 2/3`), so the block renders the
--- questions with the labels the user picked, from `result.details`. Question
--- ids are the join key; the positional fallback keeps a details table without
--- ids usable.
---@param history pi.ChatHistory
---@param args table?
---@param result table?
---@param is_error boolean?
---@param insert_at integer?
---@return integer?
local function render_ask_block(history, args, result, is_error, insert_at)
    local details = type(result) == "table" and result.details or nil
    if type(details) ~= "table" then
        -- No details (an older extension, or an aborted call): fall back to the
        -- reply text, same as default_renderer.on_end.
        return render_result_output(history, args, result, is_error, insert_at)
    end
    if details.cancelled then
        return render_body_line(history, AskStrings.t("cancelled"), "PiAskCancelled", insert_at)
    end
    local questions = type(details.questions) == "table" and details.questions or {}
    local answers = type(details.answers) == "table" and details.answers or {}
    insert_at = render_body_line(history, AskStrings.questions_header(#questions), "PiAskHeader", insert_at)
    if #answers == 0 then
        -- No answer records at all: the header count is all this block knows.
        return insert_at
    end
    ---@type table<string, table>
    local by_id = {}
    for _, answer in ipairs(answers) do
        if type(answer) == "table" and answer.id ~= nil then
            by_id[tostring(answer.id)] = answer
        end
    end
    for index, question in ipairs(questions) do
        local q = type(question) == "table" and question or {}
        local answer = by_id[tostring(q.id)] or answers[index]
        local branch = index == #questions and "  └─ " or "  ├─ "
        local header = type(q.header) == "string" and q.header or tostring(q.id or "")
        local line, hl
        if type(answer) == "table" and answer.answered then
            hl = "PiAskAnswer"
            local detail
            if answer.custom then
                detail = AskStrings.t("wrote") .. tostring(answer.custom)
            elseif type(answer.labels) == "table" and #answer.labels > 0 then
                ---@type string[]
                local labels = {}
                for _, label in ipairs(answer.labels) do
                    labels[#labels + 1] = tostring(label)
                end
                detail = table.concat(labels, ", ")
            end
            line = branch .. header .. " ✓" .. (detail and (" " .. detail) or "")
        else
            hl = "PiAskCancelled"
            line = branch .. header .. " · " .. AskStrings.t("unanswered")
        end
        insert_at = render_body_line(history, line, hl, insert_at)
    end
    return insert_at
end

---@type table<string, pi.ToolRenderer>
local renderers = {
    -- Synthetic block rendered by pi.nvim (not a real tool call): the
    -- description produced by the vision fallback for non-vision models.
    vision = {
        input_visible = 1,
        output_visible = 8,
        row_detail = function(args)
            if type(args) == "table" and type(args.model) == "string" and vim.trim(args.model) ~= "" then
                return args.model
            end
            return nil
        end,
        on_start = function(history, args)
            if args and type(args.model) == "string" and args.model ~= "" then
                render_body_line(history, args.model)
            end
        end,
        on_end = render_result_output,
    },
    -- Ask tool: a blocking questions window. The block body is the answer
    -- record, so it never collapses (a folded answer list hides the very thing
    -- the user clicked), and it has no on_start: while the window is open the
    -- window itself is the UI, and the empty block costs one row.
    ask = {
        always_expanded = true,
        on_end = render_ask_block,
    },
    bash = {
        input_visible = 1,
        output_visible = 1,
        on_start = function(history, args)
            if args and (args.command or args.cmd) then
                local cmd = args.command or args.cmd
                local lines = vim.split(cmd, "\n", { plain = true })
                render_input(history, lines, "bash")
            end
        end,
        on_end = function(history, _, result, _, insert_at)
            local text = extract_result_text(result)
            if text and text ~= "" then
                insert_at = render_output(history, text, insert_at)
            end
            return insert_at
        end,
    },
    -- wait_task blocks on a background bash task and returns that task's
    -- output, so it renders like a bash block with the command instead of the
    -- task id: the result body is the only place a backgrounded command's
    -- output reaches the chat, so it must never be hidden on a single line.
    wait_task = {
        input_visible = 1,
        output_visible = 6,
        row_detail = wait_task_row_detail,
        on_start = function(history, args)
            if not (args and type(args.task_id) == "string") then
                return
            end
            local line = wait_task_label(args.task_id)
            if type(args.timeout_ms) == "number" and args.timeout_ms > 0 then
                line = string.format("%s (timeout %ds)", line, math.floor(args.timeout_ms / 1000))
            end
            -- What the wait is looking for belongs in the body: a bare
            -- `wait_task · id` reads the same whether it waits for an exit or
            -- for a readiness line, and the needle is the only thing that says
            -- which. `wait_task_row_detail` owns that suffix; this row just
            -- inserts the timeout ahead of it.
            local needle_text = M.optional_arg(args["until"])
            if needle_text then
                needle_text = truncate_detail(M.flatten_line(needle_text), WAIT_TASK_UNTIL_WIDTH)
                line = string.format('%s · until "%s"', line, needle_text)
            end
            render_body_line(history, line)
        end,
        inline_status = wait_task_status,
        on_end = function(history, _, result, _, insert_at)
            local text = extract_result_text(result)
            if text and text ~= "" then
                insert_at = render_output(history, text, insert_at)
            end
            return insert_at
        end,
    },
    -- stop_task is the model-side counterpart of the panel's `x`. The body names
    -- the task the same way wait_task does (command · id) — a bare id says
    -- nothing about what was just stopped — and the header carries an escalation
    -- so a SIGKILL is distinguishable from a clean SIGTERM stop.
    stop_task = {
        input_visible = 1,
        output_visible = 6,
        row_detail = stop_task_row_detail,
        on_start = function(history, args)
            if not (args and type(args.task_id) == "string") then
                return
            end
            local line = wait_task_label(args.task_id)
            if type(args.timeout_ms) == "number" and args.timeout_ms > 0 then
                line = string.format("%s (grace %ds)", line, math.floor(args.timeout_ms / 1000))
            end
            render_body_line(history, line)
        end,
        inline_status = stop_task_status,
        on_end = function(history, _, result, _, insert_at)
            local text = extract_result_text(result)
            if text and text ~= "" then
                insert_at = render_output(history, text, insert_at)
            end
            return insert_at
        end,
    },
    -- task_input feeds a background task's stdin. The body names the task
    -- (command · id, like wait_task/stop_task) and quotes what was written, so a
    -- block reads as "sent this line to that process"; the answer is the output.
    task_input = {
        input_visible = 2,
        output_visible = 6,
        row_detail = function(args)
            if type(args) ~= "table" or type(args.task_id) ~= "string" or vim.trim(args.task_id) == "" then
                return nil
            end
            local line = wait_task_label(args.task_id)
            local data = first_detail_line(args.data)
            if type(args.data) == "string" and vim.trim(args.data) ~= "" then
                local flat = vim.trim(M.flatten_line(args.data))
                if flat ~= "" then
                    data = flat
                end
            end
            if data then
                return line .. " → " .. data
            end
            return line
        end,
        on_start = function(history, args)
            if not (args and type(args.task_id) == "string") then
                return
            end
            local line = wait_task_label(args.task_id)
            if args.newline == false then
                line = line .. " (no newline)"
            end
            render_body_line(history, line)
            local data = args.data
            if type(data) ~= "string" then
                return
            end
            data = M.flatten_line(data)
            if data == "" then
                return
            end
            if vim.fn.strdisplaywidth(data) > WAIT_TASK_COMMAND_WIDTH then
                data = vim.fn.strcharpart(data, 0, WAIT_TASK_COMMAND_WIDTH - 1) .. "…"
            end
            render_body_line(history, "→ " .. data)
        end,
        inline_status = task_input_status,
        on_end = function(history, _, result, _, insert_at)
            local text = extract_result_text(result)
            if text and text ~= "" then
                insert_at = render_output(history, text, insert_at)
            end
            return insert_at
        end,
    },
    -- list_tasks has no meaningful input: the list in the result is the whole
    -- point, so the output keeps its room instead of collapsing to one line.
    -- Its body is rendered from the pre-split rows (command · id · state ·
    -- elapsed, like wait_task names a task) rather than from the extension's
    -- id-first model text; a result without that payload falls back to the text.
    list_tasks = {
        input_visible = 1,
        output_visible = 12,
        on_start = function(history, args)
            if args and args.include_finished == true then
                render_body_line(history, "including finished tasks")
            end
        end,
        on_end = function(history, _, result, is_error, insert_at)
            local rows = not is_error and list_tasks_rows(result)
            if rows then
                for _, row in ipairs(rows) do
                    insert_at = render_body_line(history, row, nil, insert_at)
                end
                return insert_at
            end
            return render_result_output(history, nil, result, is_error, insert_at)
        end,
    },
    -- codemode: the input is raw JavaScript, so the block body is the script
    -- itself; the result body is rebuilt from the parsed wire record (nested
    -- tool-call rows, then the numbered/console/error output sections) by
    -- lua/pi/codemode/tool_ui.lua. The first on_end row MUST be the empty
    -- separator: extract_tool_sections() treats it as render_output()'s blank
    -- line and uses it to split input from output.
    codemode = {
        input_visible = 1,
        output_visible = 3,
        row_detail = function(args)
            if type(args) ~= "table" then
                return nil
            end
            return first_detail_line(args.code)
        end,
        -- The live rows come from the message, not from the tool input.
        on_update = function(_, _, msg)
            return codemode_live_rows(msg)
        end,
        on_start = function(history, args)
            local code = args and args.code
            if type(code) ~= "string" then
                return
            end
            code = code:gsub("\r", "")
            -- Parenthesised: gsub returns the replacement count as a second
            -- value, which vim.trim() would take as its options mask.
            code = vim.trim((code:gsub("%s+$", ""))) -- drop trailing blank lines only
            if code == "" then
                return
            end
            render_input(history, vim.split(code, "\n", { plain = true }), "javascript")
        end,
        on_end = function(history, _, result, is_error, insert_at)
            local parsed = CodemodeToolUi.parse(result)
            if not parsed then
                -- Not a codemode-shaped result (e.g. a blocked call): default rendering.
                return render_result_output(history, nil, result, is_error, insert_at)
            end
            -- Every row goes through render_code_row(), not render_body_line():
            -- call args, JSON payloads and stack traces carry indentation that
            -- flatten_line() would collapse.
            ---@type pi.CodemodeRow[]
            local body = { { text = "" } }
            vim.list_extend(body, CodemodeToolUi.format_calls(parsed))
            vim.list_extend(body, CodemodeToolUi.format_sections(parsed))

            -- Close a fence the script's own output left open: pi truncates
            -- long output, so a ```snippet``` pair can arrive half-eaten and
            -- an unmatched ``` opens a code block that swallows the footer and
            -- every later message. The hint is virtual text — it must never
            -- become part of the fence row itself.
            local quoted = {} ---@type string[]
            for _, row in ipairs(body) do
                quoted[#quoted + 1] = row.text
            end
            local open_fence = open_fence_length(quoted)
            if open_fence then
                body[#body + 1] = { text = string.rep("`", open_fence) }
            end

            for _, row in ipairs(body) do
                insert_at = render_code_row(history, row.text, row.hl, insert_at)
            end
            if open_fence then
                local close_row = insert_at and (insert_at - 1) or (vim.api.nvim_buf_line_count(history:buf()) - 1)
                vim.api.nvim_buf_set_extmark(history:buf(), history:ns(), close_row, open_fence, {
                    virt_text = { { " ← auto-closed", "PiWarning" } },
                    virt_text_pos = "inline",
                })
            end
            return insert_at
        end,
        inline_status = function(result)
            return CodemodeToolUi.summary(result)
        end,
    },
    read = {
        inline = true,
        row_detail = function(args, base)
            if type(args) ~= "table" then
                return nil
            end
            local path = args.path
            if type(path) ~= "string" or vim.trim(path) == "" then
                path = args.file_path
            end
            if type(path) ~= "string" or vim.trim(path) == "" then
                return nil
            end
            return Path.display(path, { base = (type(base) == "string" and base ~= "") and base or nil })
        end,
        -- The inline line is the highest-frequency path in the history, so it
        -- shows the file name only. Lossy: `gf` resolves the real path from the
        -- block's arguments, not from this text.
        inline_text = function(history, args)
            local path = args and (args.path or args.file_path)
            if not path then
                return nil
            end
            return Path.display(path, { base = history and history._cwd, basename = true })
        end,
        inline_status = function(result)
            local text = extract_result_text(result)
            if text then
                local n = select(2, text:gsub("\n", "\n")) + 1
                return "(" .. n .. " lines)"
            end
        end,
    },
    edit = {
        -- The diff IS the input of an edit: it is what the reader reviews, so
        -- it must never be collapsed away or width-elided. `always_expanded`
        -- short-circuits _maybe_collapse_tool() before any threshold (line
        -- count *and* window width) is applied, and — because the block then
        -- never stores a collapsed view — makes <Tab> inert for it too.
        always_expanded = true,
        on_start = function(history, args)
            if args and (args.path or args.file_path) then
                render_body_line(history, display_path(history, args.path or args.file_path))
            end
        end,
        on_end = function(history, args, _, _, insert_at)
            if not args then
                return insert_at
            end

            -- NOTE: This renders the *proposed* diff (oldText→newText). When a
            -- permission extension lets the user accept-with-modifications, the
            -- actual applied content may differ. We can't distinguish accept from
            -- accept-with-modifications here — both arrive as [accepted] with
            -- isError flipped to false, and the modified content lives only in
            -- the extension's free-form reason text. Fixing this would require
            -- structured result metadata (e.g. a details field), not available today.

            local path = args.path or args.file_path
            local edits = args.edits
            if type(edits) ~= "table" or #edits == 0 then
                return insert_at
            end

            local content = nil
            if path then
                local abs = Path.resolve(path, history and history._cwd)
                for _, b in ipairs(vim.api.nvim_list_bufs()) do
                    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == abs then
                        content = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
                        break
                    end
                end
                if not content then
                    local f = io.open(abs, "r")
                    if f then
                        content = f:read("*a")
                        f:close()
                    end
                end
            end

            local replacements = {}
            if content then
                for _, edit in ipairs(edits) do
                    local old_text = edit.oldText
                    if type(old_text) == "string" and old_text ~= "" then
                        local search_from = 1
                        while true do
                            local s, e = content:find(old_text, search_from, true)
                            if not s then
                                break
                            end

                            local overlaps = false
                            for _, existing in ipairs(replacements) do
                                if not (e < existing.start_pos or s > existing.end_pos) then
                                    overlaps = true
                                    break
                                end
                            end

                            if not overlaps then
                                replacements[#replacements + 1] = {
                                    start_pos = s,
                                    end_pos = e,
                                    old_text = old_text,
                                    new_text = edit.newText or "",
                                }
                                break
                            end

                            search_from = s + 1
                        end
                    end
                end

                table.sort(replacements, function(a, b)
                    return a.start_pos < b.start_pos
                end)
            end

            if #replacements > 0 then
                for _, replacement in ipairs(replacements) do
                    local _, count = content:sub(1, replacement.start_pos - 1):gsub("\n", "\n")
                    insert_at = render_diff(history, replacement.old_text, replacement.new_text, count, path, insert_at)
                end
                return insert_at
            end

            for _, edit in ipairs(edits) do
                local old_text = type(edit.oldText) == "string" and edit.oldText or ""
                local new_text = type(edit.newText) == "string" and edit.newText or ""
                insert_at = render_diff(history, old_text, new_text, 0, path, insert_at)
            end

            return insert_at
        end,
    },
    write = {
        -- Same rule as `edit`: the rendered new-file diff is the content the
        -- reader came for, so it stays visible at any length and any width.
        always_expanded = true,
        on_start = function(history, args)
            if not args then
                return
            end
            local path = args.path or args.file_path
            if path then
                render_body_line(history, display_path(history, path))
                -- Snapshot original content before the tool writes the file.
                -- Stash on args so on_end can diff against it.
                -- Skip during replay — file state no longer matches the original session.
                if history._replaying then
                    return
                end
                local abs_path = Path.resolve(path, history and history._cwd)
                local original
                for _, b in ipairs(vim.api.nvim_list_bufs()) do
                    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == abs_path then
                        original = table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
                        break
                    end
                end
                if not original then
                    local f = io.open(abs_path, "r")
                    if f then
                        original = f:read("*a")
                        f:close()
                    end
                end
                args._original_content = original or ""
            end
        end,
        on_end = function(history, args, _, _, insert_at)
            if not args or not args.content then
                return insert_at
            end
            local original = args._original_content
            if not original then
                return insert_at
            end
            local path = args.path or args.file_path
            return render_diff(history, original, args.content, 0, path, insert_at)
        end,
    },
    -- pi-web-access extension tools: compact input summary + collapse
    -- thresholds (long search answers / page content collapse by default);
    -- output rendering matches default_renderer.
    web_search = {
        input_visible = 1,
        output_visible = 1,
        row_detail = web_search_row_detail,
        on_start = function(history, args)
            if not args then
                return
            end
            local query = args.query
            if type(query) == "string" and query ~= "" then
                render_body_line(history, query)
                return
            end
            local queries = args.queries
            if type(queries) == "table" and #queries > 0 then
                local parts = {}
                for i = 1, math.min(#queries, 3) do
                    if type(queries[i]) == "string" and queries[i] ~= "" then
                        parts[#parts + 1] = queries[i]
                    end
                end
                if #parts > 0 then
                    local line = table.concat(parts, " · ")
                    if #queries > 3 then
                        line = line .. " · …(+" .. (#queries - 3) .. ")"
                    end
                    render_body_line(history, line)
                end
            end
        end,
        on_end = render_result_output,
    },
    fetch_content = {
        input_visible = 1,
        output_visible = 1,
        row_detail = fetch_content_row_detail,
        on_start = function(history, args)
            if not args then
                return
            end
            local url = args.url
            if type(url) == "string" and url ~= "" then
                render_body_line(history, url)
                return
            end
            local urls = args.urls
            if type(urls) == "table" then
                for _, u in ipairs(urls) do
                    if type(u) == "string" and u ~= "" then
                        render_body_line(history, u)
                    end
                end
            end
        end,
        on_end = render_result_output,
    },
    source_check = {
        input_visible = 1,
        output_visible = 1,
        row_detail = function(args)
            if type(args) ~= "table" or type(args.claim) ~= "string" or vim.trim(args.claim) == "" then
                return nil
            end
            local flat = vim.trim(M.flatten_line(args.claim))
            return flat ~= "" and flat or nil
        end,
        on_start = function(history, args)
            if args and type(args.claim) == "string" and args.claim ~= "" then
                render_body_line(history, args.claim)
            end
        end,
        on_end = render_result_output,
    },
    get_search_content = {
        input_visible = 1,
        output_visible = 1,
        row_detail = search_content_row_detail,
        on_start = function(history, args)
            if not args then
                return
            end
            local parts = {}
            for _, key in ipairs({ "responseId", "query" }) do
                local value = M.optional_arg(args[key])
                if value then
                    parts[#parts + 1] = value
                end
            end
            if type(args.queryIndex) == "number" then
                parts[#parts + 1] = "queryIndex " .. args.queryIndex
            end
            local url = M.optional_arg(args.url)
            if url then
                parts[#parts + 1] = url
            end
            if type(args.urlIndex) == "number" then
                parts[#parts + 1] = "urlIndex " .. args.urlIndex
            end
            if #parts > 0 then
                render_body_line(history, table.concat(parts, " · "))
            end
        end,
        on_end = render_result_output,
    },
    list_subagents = {
        inline = true,
        display_name = function()
            return SubToolUi.display_name("list_subagents")
        end,
        inline_status = function(result)
            return SubToolUi.list_subagents_status(SubToolUi.result_details(result))
        end,
    },
    read_subagent = {
        inline = true,
        display_name = function()
            return SubToolUi.display_name("read_subagent")
        end,
        inline_text = function(_, args)
            if not args or type(args.target) ~= "string" then
                return nil
            end
            return SubToolUi.child_name(args.target) or SubToolUi.short_id(args.target)
        end,
        inline_status = function(result)
            local details = SubToolUi.result_details(result)
            local lines = details and details.lines
            if type(lines) == "table" then
                local lang = SubToolUi.resolve_lang()
                if lang == "zh" then
                    return ("(%d 行)"):format(#lines)
                end
                return ("(%d lines)"):format(#lines)
            end
            local text = extract_result_text(result)
            if text then
                local n = select(2, text:gsub("\n", "\n")) + 1
                local lang = SubToolUi.resolve_lang()
                if lang == "zh" then
                    return ("(%d 行)"):format(n)
                end
                return ("(%d lines)"):format(n)
            end
        end,
    },
    dispatch_subagents = {
        inline = function(args)
            return SubToolUi.dispatch_inline(args)
        end,
        row_detail = function(args)
            if type(args) ~= "table" or type(args.items) ~= "table" or #args.items <= 1 then
                return nil
            end
            local line = SubToolUi.item_label(args.items[1])
            if #args.items > 1 then
                line = line .. " · …(+" .. (#args.items - 1) .. ")"
            end
            return line
        end,
        display_name = function()
            return SubToolUi.display_name("dispatch_subagents")
        end,
        inline_text = function(_, args)
            if SubToolUi.dispatch_inline(args) then
                return SubToolUi.dispatch_inline_detail(args)
            end
            return SubToolUi.dispatch_header_detail(args)
        end,
        -- A single item is inline whatever `wait` says, so its row is written
        -- before the batch result exists and `inline_text` can only show the
        -- item's *request* (a borrowed path, or `+new` / a requested name for
        -- `worktree.create`, which has no checkout yet). Once the result lands
        -- the row is rewritten to the checkout the child actually got.
        inline_result_text = function(args, result)
            if not SubToolUi.dispatch_inline(args) then
                return nil
            end
            return SubToolUi.dispatch_inline_detail(args, SubToolUi.result_details(result))
        end,
        -- Counters, plus the one item's error excerpt: an inline row has no body
        -- to carry why a dispatch did not run.
        inline_status = function(result)
            return SubToolUi.dispatch_inline_status(SubToolUi.result_details(result))
        end,
        -- No input_visible/output_visible thresholds: the item status rows
        -- (on_start, rewritten in place on_end) are the signal content
        -- (edit-like), so the block stays fully expanded by default in every
        -- phase (running / completed wait:true / completed wait:false / replay).
        -- The only remaining fold trigger is the generic window-width overflow
        -- truncation in history.lua.
        on_start = function(history, args)
            if SubToolUi.dispatch_inline(args) or type(args) ~= "table" or type(args.items) ~= "table" then
                return
            end
            for i, item in ipairs(args.items) do
                local prefix = i == #args.items and "  └─ " or "  ├─ "
                local label = SubToolUi.item_label(item)
                local cfg = SubToolUi.item_config_label(item)
                if cfg then
                    label = label .. " (" .. cfg .. ")"
                end
                render_body_line(history, prefix .. label)
            end
        end,
        on_end = function(history, args, result, is_error, insert_at)
            if SubToolUi.dispatch_inline(args) then
                return insert_at
            end
            local details = SubToolUi.result_details(result)
            local rows = SubToolUi.dispatch_rows(args, details)
            local n = type(args) == "table" and type(args.items) == "table" and #args.items or 0

            if rows then
                -- Assemble one line per row. The mark's byte col is taken from
                -- the flattened prefix: "  ├─ " collapses to " ├─ " here, so
                -- raw #row.prefix would point one byte past the mark.
                local texts, mark_starts = {}, {}
                for i, row in ipairs(rows) do
                    local line = M.flatten_line(row.prefix)
                    mark_starts[i] = #line
                    if row.mark ~= "" then
                        line = line .. row.mark .. " "
                    end
                    line = line .. row.label
                    if row.excerpt then
                        line = line .. " — " .. row.excerpt
                    end
                    texts[i] = M.flatten_line(line)
                end

                if insert_at and insert_at >= n and #texts == n then
                    -- In-place rewrite of the on_start tree: same row count, so
                    -- insert_at (the tail anchor) stays valid and history draws
                    -- the generic footer right after the rows.
                    local row_start = insert_at - n
                    history:_replace_lines(row_start, insert_at, texts)
                    for i, row in ipairs(rows) do
                        paint_dispatch_row(history, row_start + i - 1, row, texts[i], mark_starts[i])
                    end
                    return insert_at
                end

                -- Fallback: no tail anchor to rewrite (block never registered,
                -- e.g. a tool call id was never supplied) — append instead.
                for i, row in ipairs(rows) do
                    local at
                    if insert_at then
                        local next_at
                        at, next_at = history:_insert_lines(insert_at, { texts[i] })
                        insert_at = next_at
                    else
                        at = history:_append_lines({ texts[i] })
                    end
                    paint_dispatch_row(history, at, row, texts[i], mark_starts[i])
                end
                return insert_at
            end

            -- No rows (details missing, or parseable without an items table):
            -- keep the on_start tree and surface the tool-level error, if any,
            -- as a single line after it.
            local err_text = type(details) == "table" and type(details.error) == "string" and details.error or nil
            if not err_text or err_text == "" then
                err_text = extract_result_text(result)
            end
            if err_text and err_text ~= "" then
                insert_at = render_body_line(history, "  ! " .. SubToolUi.excerpt(err_text), "PiToolError", insert_at)
            end
            return insert_at
        end,
    },
    poll_subagents = {
        inline = true,
        display_name = function()
            return SubToolUi.display_name("poll_subagents")
        end,
        inline_text = function(_, args)
            return SubToolUi.batch_items_text(args and args.batch_id)
        end,
        inline_status = function(result)
            return SubToolUi.batch_outcome_text(SubToolUi.result_details(result))
        end,
    },
    wait_subagents = {
        inline = true,
        row_detail = function(args)
            if type(args) ~= "table" then
                return nil
            end
            return SubToolUi.batch_items_text(args.batch_id)
        end,
        display_name = function()
            return SubToolUi.display_name("wait_subagents")
        end,
        inline_text = function(_, args)
            local text = SubToolUi.batch_items_text(args and args.batch_id)
            if text and type(args.timeout_ms) == "number" and args.timeout_ms > 0 then
                text = string.format("%s (timeout %ds)", text, math.floor(args.timeout_ms / 1000))
            end
            return text
        end,
        inline_status = function(result)
            return SubToolUi.batch_outcome_text(SubToolUi.result_details(result))
        end,
    },
    list_batches = {
        inline = true,
        display_name = function()
            return SubToolUi.display_name("list_batches")
        end,
        inline_status = function(result)
            return SubToolUi.list_batches_status(SubToolUi.result_details(result))
        end,
    },
    message_subagent = {
        inline = true,
        row_detail = function(args, base)
            if type(args) ~= "table" or type(args.target) ~= "string" or vim.trim(args.target) == "" then
                return nil
            end
            local name = SubToolUi.child_name(args.target, base) or SubToolUi.short_id(args.target)
            if not name or name == "" then
                return nil
            end
            if type(args.message) == "string" then
                local msg = vim.trim(M.flatten_line(args.message))
                if msg ~= "" then
                    return name .. " · " .. msg
                end
            end
            return name
        end,
        display_name = function()
            return SubToolUi.display_name("message_subagent")
        end,
        inline_text = function(_, args)
            if type(args) ~= "table" or type(args.target) ~= "string" then
                return nil
            end
            return SubToolUi.child_name(args.target) or SubToolUi.short_id(args.target)
        end,
        -- pi's receipt for an *accepted* message (`queued` / `handled` /
        -- `started`), plus `steer→queue` when the steer had to become a queued
        -- follow-up: the correction then waits for the child to stop instead of
        -- landing before its next LLM call, and the row must not hide that.
        inline_status = function(result)
            return SubToolUi.message_status(SubToolUi.result_details(result))
        end,
    },
    stop_subagents = {
        inline = true,
        display_name = function()
            return SubToolUi.display_name("stop_subagents")
        end,
        inline_text = function(_, args)
            if type(args) ~= "table" or type(args.targets) ~= "table" or #args.targets == 0 then
                return nil
            end
            local names = {}
            for _, id in ipairs(args.targets) do
                names[#names + 1] = SubToolUi.child_name(id) or SubToolUi.short_id(id) or id
            end
            local joined = table.concat(names, ", ")
            if #joined > 60 then
                joined = joined:sub(1, 57) .. "…"
            end
            return joined
        end,
        inline_status = function(result, is_error)
            if is_error then
                return nil
            end
            local details = SubToolUi.result_details(result)
            local n = details and details.stopped
            if type(n) ~= "number" then
                return nil
            end
            local lang = SubToolUi.resolve_lang()
            if lang == "zh" then
                return ("已停止 %d"):format(n)
            end
            return ("stopped %d"):format(n)
        end,
    },

    -- Todo tool: the result's details carry the full list, so the block body
    -- renders the three-state checklist itself (✓ / ◐ / ○) instead of the
    -- extension's fixed reply text (see lua/pi/todo/tool_ui.lua). The block
    -- always renders the whole checklist and never auto-collapses, whatever
    -- the item count: a folded checklist would hide the state it conveys.
    todo_write = {
        always_expanded = true,
        display_name = function()
            return TodoToolUi.display_name("todo_write")
        end,
        on_end = function(history, _, result, is_error, insert_at)
            local details = TodoToolUi.result_details(result)
            -- Validation rejections return a normal result (never isError) with
            -- details.error set (see extensions/todo.ts errorDetails); fall back
            -- to the extension's reply text so the user sees the error.
            local has_error = type(result) == "table"
                and type(result.details) == "table"
                and result.details.error ~= nil
            if is_error or has_error or not details or (details.total or 0) == 0 then
                -- Errors and empty lists fall back to the extension's fixed
                -- reply text (same behavior as default_renderer.on_end).
                return render_result_output(history, nil, result, nil, insert_at)
            end
            -- No max_items here: the chat block shows the entire list (the
            -- sub-session viewer still truncates via format_lines' option).
            local lines = TodoToolUi.format_lines(details)
            for _, line in ipairs(lines) do
                insert_at = render_body_line(history, line, nil, insert_at)
            end
            return insert_at
        end,
    },

    -- Built-in read-only tools: compact input summary + collapse thresholds
    grep = {
        input_visible = 1,
        output_visible = 1,
        row_detail = grep_row_detail,
        on_start = function(history, args)
            if not args then
                return
            end
            local pattern = type(args.pattern) == "string" and args.pattern or ""
            local path = display_dir_path(history, M.optional_arg(args.path) or ".")
            local line = string.format("/%s/ in %s", pattern, path)
            local glob = M.optional_arg(args.glob)
            if glob then
                line = line .. string.format(" (%s)", glob)
            end
            if args.limit ~= nil then
                line = line .. string.format(" limit %s", args.limit)
            end
            render_body_line(history, line)
        end,
        on_end = render_result_output,
    },
    find = {
        input_visible = 1,
        output_visible = 1,
        row_detail = find_row_detail,
        on_start = function(history, args)
            if not args then
                return
            end
            local pattern = type(args.pattern) == "string" and args.pattern or ""
            local path = display_dir_path(history, M.optional_arg(args.path) or ".")
            local line = string.format("%s in %s", pattern, path)
            if args.limit ~= nil then
                line = line .. string.format(" (limit %s)", args.limit)
            end
            render_body_line(history, line)
        end,
        on_end = render_result_output,
    },
    ls = {
        input_visible = 1,
        output_visible = 1,
        row_detail = ls_row_detail,
        on_start = function(history, args)
            if not args then
                return
            end
            local path = display_dir_path(history, M.optional_arg(args.path) or ".")
            local line = path
            if args.limit ~= nil then
                line = line .. string.format(" (limit %s)", args.limit)
            end
            render_body_line(history, line)
        end,
        on_end = render_result_output,
    },
}

renderers.glob = renderers.find

---@type pi.ToolRenderer
local default_renderer = {
    input_visible = 1,
    output_visible = 1,
    on_start = function(history, args)
        if not args then
            return
        end
        -- Show the first short string value as a summary line
        for _, key in ipairs({ "url", "path", "file_path", "query", "command", "cmd" }) do
            local val = args[key]
            if type(val) == "string" and val ~= "" then
                render_body_line(history, val)
                return
            end
        end
        -- Fallback: first string arg that fits on one line
        for _, val in pairs(args) do
            if type(val) == "string" and val ~= "" and not val:find("\n") and #val <= 200 then
                render_body_line(history, val)
                return
            end
        end
    end,
    on_end = function(history, _, result, _, insert_at)
        local text = extract_result_text(result)
        if text and text ~= "" then
            insert_at = render_output(history, text, insert_at)
        end
        return insert_at
    end,
}

---@param tool_name string
---@return pi.ToolRenderer
function M.get_renderer(tool_name)
    return renderers[tool_name] or default_renderer
end

--- Quiet render (assistant_render = "grouped"): pure summary helpers -------------
--
-- These decide what a collapsed run of thinking/tool calls looks like: the
-- breakdown in the summary row, the pinned `edit`/`write` rows, and the single
-- error line of a failed call. They are buffer-free by design — they run while
-- the run's inner rows are *hidden*, so anything that read the current buffer
-- or a window would either be wrong or force a restore just to measure text.

--- Plural display form per tool name. Names outside this map keep their own
--- name (`codemode` -> `2 codemode`) instead of an invented word.
---@type table<string, string>
local TOOL_PLURALS = {
    read = "reads",
    write = "writes",
    edit = "edits",
    grep = "greps",
    find = "finds",
    ls = "ls",
    bash = "bash",
}

--- Tool-call breakdown of a run, counted in first-appearance order.
---
--- `{"read", "read", "grep"}` -> `"2 reads, grep"`. A count of one is the bare
--- display name (a summary row that says `1 read` is noise), plurals come from
--- TOOL_PLURALS. Empty or malformed input yields `""`, so a caller can join the
--- result into a ` · `-separated summary unconditionally.
---@param tool_names string[] tool names in call order (repeats allowed)
---@return string breakdown
function M.run_breakdown(tool_names)
    if type(tool_names) ~= "table" then
        return ""
    end
    local order, counts = {}, {}
    for _, name in ipairs(tool_names) do
        if type(name) == "string" and name ~= "" then
            if not counts[name] then
                order[#order + 1] = name
                counts[name] = 0
            end
            counts[name] = counts[name] + 1
        end
    end
    local parts = {}
    for _, name in ipairs(order) do
        local n = counts[name]
        if n > 1 then
            parts[#parts + 1] = n .. " " .. (TOOL_PLURALS[name] or name)
        else
            parts[#parts + 1] = name
        end
    end
    return table.concat(parts, ", ")
end

--- One executing thing a live run's activity row names.
---@class pi.RunLiveActivity
---@field kind "thinking"|"tool"
---@field icon string icon glyph for the row (the thinking label or the tool's own icon)
---@field name? string flattened display name (tools only)
---@field detail? string flattened argument detail (tools only)
---@field preview? string filled by the renderer for thinking (streaming text tail)

--- The activity rows of a LIVE grouped run, in display order: every executing
--- tool call oldest-first, then the streaming thought. Empty when nothing is
--- executing (the row then shows `working…`).
---
--- Pure and buffer-free: it runs on an animation tick (every `spinner`
--- refresh_rate ms), so it never reads the buffer or a window. Parallel calls
--- are ordered by emission `seq` (missing seq sorts last, id breaks ties) so
--- the row cannot reshuffle between ticks.
---@param active_thinking? boolean a thinking block is streaming
---@param active_tools? table<string, { name?: string, display_name?: string, detail?: string, seq?: integer }> executing calls, keyed by tool_call_id
---@return pi.RunLiveActivity[]
function M.run_live_activity(active_thinking, active_tools)
    local pending = {}
    if type(active_tools) == "table" then
        for id, info in pairs(active_tools) do
            if type(info) ~= "table" then
                info = {}
            end
            -- `math.huge` for a missing seq keeps the order independent of
            -- `pairs` iteration; the id breaks seq ties the same way.
            local seq = type(info.seq) == "number" and info.seq or math.huge
            local raw_name = type(info.name) == "string" and info.name or ""
            if raw_name == "" then
                raw_name = "tool"
            end
            -- Trim the display name as well: the label is padded at the end of a
            -- row, so a stray pad would read as a gap between icon and name.
            local name = type(info.display_name) == "string"
                    and M.flatten_line(info.display_name):gsub("^%s+", ""):gsub("%s+$", "")
                or ""
            if name == "" then
                name = M.flatten_line(raw_name):gsub("^%s+", ""):gsub("%s+$", "")
            end
            local detail = nil
            if type(info.detail) == "string" then
                local flat = M.flatten_line(info.detail):gsub("^%s+", ""):gsub("%s+$", "")
                if flat ~= "" then
                    detail = flat
                end
            end
            pending[#pending + 1] = {
                id = tostring(id),
                seq = seq,
                entry = {
                    kind = "tool",
                    icon = M.get_tool_icon(raw_name),
                    name = name,
                    detail = detail,
                    seq = seq,
                },
            }
        end
    end

    table.sort(pending, function(a, b)
        if a.seq ~= b.seq then
            return a.seq < b.seq
        end
        return a.id < b.id
    end)

    local rows = {}
    for _, item in ipairs(pending) do
        rows[#rows + 1] = item.entry
    end
    if active_thinking then
        rows[#rows + 1] = {
            kind = "thinking",
            icon = Ansi.strip(require("pi.config").options.labels.thinking),
            seq = math.huge,
        }
    end
    return rows
end

--- Added/removed line counts of a unified diff between two strings.
---@param old_text string
---@param new_text string
---@return integer added
---@return integer removed
local function diff_line_counts(old_text, new_text)
    if not old_text:find("\n$") then
        old_text = old_text .. "\n"
    end
    if not new_text:find("\n$") then
        new_text = new_text .. "\n"
    end
    local ok, diff_text = pcall(vim.diff, old_text, new_text, { result_type = "unified" })
    if not ok or type(diff_text) ~= "string" then
        return 0, 0
    end
    local added, removed = 0, 0
    for line in (diff_text .. "\n"):gmatch("([^\n]*)\n") do
        local lead = line:sub(1, 1)
        -- `---`/`+++` are file headers, not content, and only appear when the
        -- caller passes `labels`; skipping them keeps the count stable either way.
        if lead == "+" and line:sub(1, 3) ~= "+++" then
            added = added + 1
        elseif lead == "-" and line:sub(1, 3) ~= "---" then
            removed = removed + 1
        end
    end
    return added, removed
end

--- Bounded memo of `edit_counts` answers, keyed by tool name + call text.
--- Grouped rendering asks for the same call repeatedly (every summary
--- re-render and pinned-view rebuild), so the diff itself is paid once.
--- `false` records a call with nothing countable (see `compute_edit_counts`).
---@type table<string, pi.EditCounts|false>
local diffstat_memo = {}

---@type integer
local diffstat_memo_size = 0

--- Clear the whole memo once it holds this many answers: the entries are tiny
--- and re-deriving one is a single diff, so a wholesale reset is cheaper and
--- simpler than any eviction order.
local DIFFSTAT_MEMO_LIMIT = 512

--- Cache key of one `edit_counts` call: the tool name plus every text the
--- computation reads, each preceded by its length so adjacent segments cannot
--- shift into each other. Nil-safe on malformed input (the computation then
--- answers nil, which is cached like any other answer).
---@param tool_name string
---@param tool_input table
---@return string key
local function diffstat_key(tool_name, tool_input)
    local parts = { tool_name }
    local function add(text)
        parts[#parts + 1] = #text .. ":" .. text
    end
    if tool_name == "edit" then
        local count = 0
        local edits = tool_input.edits
        if type(edits) == "table" then
            for _, edit in ipairs(edits) do
                if type(edit) == "table" then
                    count = count + 1
                    add(type(edit.oldText) == "string" and edit.oldText or "")
                    add(type(edit.newText) == "string" and edit.newText or "")
                end
            end
        end
        if count == 0 and (type(tool_input.oldText) == "string" or type(tool_input.newText) == "string") then
            add(type(tool_input.oldText) == "string" and tool_input.oldText or "")
            add(type(tool_input.newText) == "string" and tool_input.newText or "")
        end
    elseif tool_name == "write" then
        add(type(tool_input.content) == "string" and tool_input.content or "")
    end
    return table.concat(parts, "\n")
end

--- Added/removed line counts of one `edit`/`write` call.
---@class pi.EditCounts
---@field added integer
---@field removed integer

--- Added/removed line counts of one `edit`/`write` call, or nil when the call
--- carries nothing countable at all.
---
--- `edit` sums `diff_line_counts` over every replacement in `edits` (or the
--- legacy top-level `oldText`/`newText` pair the renderer still accepts) and
--- answers `{ 0, 0 }` for a patch that changes no line (which `render_diff`
--- also skips). `write` counts the lines of its content as added; nil content,
--- non-string content and whitespace-only content write no line and answer nil.
--- An unknown tool name answers nil too.
---@param tool_name string
---@param tool_input table tool call arguments
---@return pi.EditCounts? counts
local function compute_edit_counts(tool_name, tool_input)
    if tool_name == "edit" then
        local pairs_ = {}
        local edits = tool_input.edits
        if type(edits) == "table" then
            for _, edit in ipairs(edits) do
                if type(edit) == "table" then
                    pairs_[#pairs_ + 1] = {
                        old = type(edit.oldText) == "string" and edit.oldText or "",
                        new = type(edit.newText) == "string" and edit.newText or "",
                    }
                end
            end
        end
        if #pairs_ == 0 and (type(tool_input.oldText) == "string" or type(tool_input.newText) == "string") then
            pairs_[1] = {
                old = type(tool_input.oldText) == "string" and tool_input.oldText or "",
                new = type(tool_input.newText) == "string" and tool_input.newText or "",
            }
        end
        local added, removed = 0, 0
        for _, p in ipairs(pairs_) do
            local a, r = diff_line_counts(p.old, p.new)
            added = added + a
            removed = removed + r
        end
        return { added = added, removed = removed }
    end
    if tool_name == "write" then
        local content = tool_input.content
        if type(content) ~= "string" or vim.trim(content) == "" then
            return nil
        end
        -- Drop CRs and the trailing newline, then count separators: "a\nb\n"
        -- is two lines, not three (the same reading `read`'s "(N lines)" uses).
        local body = content:gsub("\r", ""):gsub("\n+$", "")
        local n = select(2, body:gsub("\n", "\n")) + 1
        return { added = n, removed = 0 }
    end
    return nil
end

--- Memoized `compute_edit_counts` answer, or nil when the call has nothing
--- countable. A repeated call (summary re-render, per-file ledger rebuild)
--- skips `vim.diff`.
---@param tool_name string
---@param tool_input table tool call arguments
---@return pi.EditCounts? counts
local function memo_edit_counts(tool_name, tool_input)
    local key = diffstat_key(tool_name, tool_input)
    local cached = diffstat_memo[key]
    if cached ~= nil then
        return cached or nil
    end
    local counts = compute_edit_counts(tool_name, tool_input)
    if diffstat_memo_size >= DIFFSTAT_MEMO_LIMIT then
        diffstat_memo = {}
        diffstat_memo_size = 0
    end
    -- `false` records a nil answer, so a repeated miss also skips the diff.
    diffstat_memo[key] = counts or false
    diffstat_memo_size = diffstat_memo_size + 1
    return counts
end

--- Added/removed line counts of one `edit`/`write` call.
---
--- `edit` sums `diff_line_counts` over `edits` (or the legacy top-level
--- `oldText`/`newText` pair); `write` counts its content lines as added.
--- Malformed input and a no-change call both answer
--- `{ added = 0, removed = 0 }`.
---
--- The answer is a copy, so a caller summing into it cannot corrupt the memo.
---@param tool_name string
---@param tool_input? table tool call arguments
---@return pi.EditCounts counts
function M.edit_counts(tool_name, tool_input)
    if type(tool_input) ~= "table" then
        return { added = 0, removed = 0 }
    end
    local counts = memo_edit_counts(tool_name, tool_input)
    if not counts then
        return { added = 0, removed = 0 }
    end
    return { added = counts.added, removed = counts.removed }
end

--- One-line diffstat of an `edit`/`write` call, or nil when there is none.
---
--- `edit` -> `"+A -M"`, summed over every replacement in `edits` (or the legacy
--- top-level `oldText`/`newText` pair), nil when the patch changes no line
--- (which `render_diff` also skips). `write` -> `"+N lines"` for the content
--- being written, nil for nil/empty/whitespace-only content. Nil also covers
--- missing args and an unknown tool name, and means "no pinned row".
---
--- Memoized through `M.edit_counts`: a repeated call (summary re-render,
--- pinned-view rebuild) skips `vim.diff`.
---@param tool_name string
---@param tool_input? table tool call arguments
---@return string? diffstat
function M.edit_diffstat(tool_name, tool_input)
    local counts = M.edit_counts(tool_name, tool_input)
    if tool_name == "edit" then
        if counts.added == 0 and counts.removed == 0 then
            return nil
        end
        return "+" .. counts.added .. " -" .. counts.removed
    end
    if tool_name == "write" then
        if counts.added == 0 then
            return nil
        end
        return "+" .. counts.added .. " lines"
    end
    return nil
end

--- Directory segments of `path`'s directory part, with a leading "" marking a
--- rooted path (so joining them with "/" and appending "/" rebuilds the prefix).
---@param path string
---@return string[] segments
local function dir_segments(path)
    local rooted = path:sub(1, 1) == "/"
    local dir = path:match("^(.*)/")
    if not dir then
        return rooted and { "" } or {}
    end
    if rooted then
        dir = dir:sub(2)
    end
    local segments = rooted and { "" } or {}
    if dir ~= "" then
        for segment in (dir .. "/"):gmatch("([^/]*)/") do
            segments[#segments + 1] = segment
        end
    end
    return segments
end

--- Longest common directory prefix of `paths`, ending with "/" ("" when none).
---
--- Only whole segments count: `{"a/b/c.ts","a/b/d.ts"}` -> `"a/b/"`, and
--- `{"a/b/c.ts","ab/d.ts"}` -> `""`. Fewer than two paths answer `""` (with one
--- path its whole directory would count as common, which pins nothing), and so
--- does a non-string entry. Absolute paths keep their leading "/"
--- (`{"/x/a.ts","/x/b.ts"}` -> `"/x/"`).
---@param paths string[]
---@return string prefix
function M.common_dir_prefix(paths)
    if type(paths) ~= "table" or #paths < 2 then
        return ""
    end
    local common = nil ---@type string[]?
    for _, path in ipairs(paths) do
        if type(path) ~= "string" or path == "" then
            return ""
        end
        local segments = dir_segments(path)
        if common == nil then
            common = segments
        else
            local keep = 0
            local limit = math.min(#common, #segments)
            while keep < limit and common[keep + 1] == segments[keep + 1] do
                keep = keep + 1
            end
            for i = #common, keep + 1, -1 do
                common[i] = nil
            end
            if keep == 0 then
                return ""
            end
        end
    end
    if not common or #common == 0 then
        return ""
    end
    return table.concat(common, "/") .. "/"
end

--- Right-hand diffstat of a per-file pinned row.
---
--- `edits == 0` (a file only written) -> `"+N lines"`; otherwise `"+A -R"`, or
--- `"+A"` when nothing was removed. Pure and type-safe: a missing or non-number
--- argument counts as 0 rather than producing `"+nil"`.
---@param added integer summed added lines
---@param removed integer summed removed lines
---@param edits integer contributing `edit` calls (0 for a write-only file)
---@return string stat
function M.edit_stat(added, removed, edits)
    local a = math.max(0, math.floor(tonumber(added) or 0))
    local r = math.max(0, math.floor(tonumber(removed) or 0))
    local e = math.floor(tonumber(edits) or 0)
    if e <= 0 then
        return "+" .. a .. " lines"
    end
    if r == 0 then
        return "+" .. a
    end
    return "+" .. a .. " -" .. r
end

--- One file a run changed, aggregated over its successful edit/write calls.
---@class pi.EditFile
---@field path string absolute resolved path (the aggregation key)
---@field first integer 1-based index into `members` of the first contributing call
---@field verbs string[] contributing tool names in call order (`{"write","edit","edit"}`)
---@field added integer summed added lines (`write` counts its content lines)
---@field removed integer summed removed lines (always 0 from `write`)
---@field writes integer number of contributing `write` calls
---@field edits integer number of contributing `edit` calls

--- Aggregate the successful edit/write calls of one run per file, in
--- first-appearance order.
---
--- Contributor rules: `member.type == "tool"`, `member.name` is `"edit"` or
--- `"write"`, `member.is_error` falsy, `input.path`/`input.file_path` a
--- non-empty string, and `M.edit_counts` answering a non-zero total. A failed
--- call, a no-op edit and a `write` with empty content contribute nothing and
--- never create a row.
---
--- `base` is the session cwd used to resolve relative paths (nil -> the process
--- cwd), so `src/a.ts` and `/abs/src/a.ts` aggregate into one entry.
--- Deterministic: the result depends only on `members` and `base`.
---@param members table[] list of `{ type?: string, name?: string, input?: table, is_error?: boolean }`
---@param base? string session cwd
---@return pi.EditFile[] files
function M.group_edits(members, base)
    local files = {} ---@type pi.EditFile[]
    if type(members) ~= "table" then
        return files
    end
    local by_path = {} ---@type table<string, pi.EditFile>
    for index, member in ipairs(members) do
        if type(member) == "table" and member.type == "tool" and not member.is_error then
            local name = member.name
            local input = member.input
            if (name == "edit" or name == "write") and type(input) == "table" then
                local raw = input.path
                if type(raw) ~= "string" or vim.trim(raw) == "" then
                    raw = input.file_path
                end
                if type(raw) == "string" and vim.trim(raw) ~= "" then
                    local counts = M.edit_counts(name, input)
                    if counts.added + counts.removed > 0 then
                        local path = Path.resolve(raw, base)
                        local file = by_path[path]
                        if not file then
                            file = {
                                path = path,
                                first = index,
                                verbs = {},
                                added = 0,
                                removed = 0,
                                writes = 0,
                                edits = 0,
                            }
                            by_path[path] = file
                            files[#files + 1] = file
                        end
                        file.verbs[#file.verbs + 1] = name
                        file.added = file.added + counts.added
                        file.removed = file.removed + counts.removed
                        if name == "write" then
                            file.writes = file.writes + 1
                        else
                            file.edits = file.edits + 1
                        end
                    end
                end
            end
        end
    end
    return files
end

--- Fragments that mark a line as the *actionable* part of a failed tool result.
--- Matching scans the result lines in order, not this list, so the first
--- failing line wins regardless of which hint it carries.
---@type string[]
local ERROR_HINTS = { "✗", "fail", "error", "expected", "received", "not found", "no such file", "denied" }

--- Width budget of a pinned failure row's error text.
local ERROR_SUMMARY_WIDTH = 120

---@param line string flattened, non-empty line
---@return boolean
local function looks_like_error(line)
    local lower = line:lower()
    for _, hint in ipairs(ERROR_HINTS) do
        if lower:find(hint, 1, true) then
            return true
        end
    end
    return false
end

--- One flattened line saying why a tool call failed, or nil.
---
--- A pinned failure row has room for one line, and the useful line is rarely
--- the first: bash errors arrive after a banner, a rejected `edit` after its
--- diffstat. So pick the first non-empty line that looks like an error and fall
--- back to the first non-empty line when nothing matches. Nil whenever
--- `is_error` is falsy — a successful call has no error to summarise.
---@param tool_name string RPC tool name (the row already shows it; reserved)
---@param result? string|table tool result text or result table
---@param is_error? boolean
---@param tool_input? table tool call arguments (unused; kept for the row layout)
---@return string? line untruncated actionable line
function M.tool_error_line(tool_name, result, is_error, tool_input)
    if not is_error then
        return nil
    end
    local text ---@type string?
    if type(result) == "string" then
        text = result
    elseif type(result) == "table" then
        text = extract_result_text(result)
    end
    if type(text) ~= "string" then
        return nil
    end
    local fallback = nil ---@type string?
    for _, raw in ipairs(vim.split(M.sanitize_text(text), "\n", { plain = true })) do
        local line = vim.trim(M.flatten_line(raw))
        if line ~= "" then
            if looks_like_error(line) then
                return line
            end
            fallback = fallback or line
        end
    end
    return fallback
end

--- One flattened line saying why a tool call failed, truncated to the pin width.
---
--- A pinned failure row has room for one line, and the useful line is rarely
--- the first: bash errors arrive after a banner, a rejected `edit` after its
--- diffstat. So pick the first non-empty line that looks like an error and fall
--- back to the first non-empty line when nothing matches. Nil whenever
--- `is_error` is falsy — a successful call has no error to summarise.
---@param tool_name string RPC tool name (the row already shows it; reserved)
---@param result? string|table tool result text or result table
---@param is_error? boolean
---@param tool_input? table tool call arguments (unused; kept for the row layout)
---@return string? summary
function M.tool_error_summary(tool_name, result, is_error, tool_input)
    local line = M.tool_error_line(tool_name, result, is_error, tool_input)
    return line and M.truncate_line(line, ERROR_SUMMARY_WIDTH) or nil
end

--- Strip leading failure marks (the configured label and common cross glyphs)
--- from an error reason, repeatedly, without touching marks inside the text.
---@param text string?
---@param failure_label? string defaults to `labels.tool_failure`
---@return string remainder
function M.strip_failure_mark(text, failure_label)
    if type(text) ~= "string" then
        return ""
    end
    text = vim.trim(M.sanitize_text(text))
    local label = failure_label
    if type(label) ~= "string" or label == "" then
        local labels = require("pi.config").options.labels
        label = labels and labels.tool_failure or nil
    end
    local marks = {} ---@type string[]
    local seen = {} ---@type table<string, boolean>
    local function add_mark(mark)
        if type(mark) ~= "string" then
            return
        end
        mark = vim.trim(M.sanitize_text(mark))
        if mark ~= "" and not seen[mark] then
            seen[mark] = true
            marks[#marks + 1] = mark
        end
    end
    add_mark(label)
    for _, mark in ipairs({ "✗", "✘", "✕", "×" }) do
        add_mark(mark)
    end
    table.sort(marks, function(a, b)
        return #a > #b
    end)
    while true do
        local stripped = false
        for _, mark in ipairs(marks) do
            if vim.startswith(text, mark) then
                text = vim.trim(text:sub(#mark + 1))
                stripped = true
                break
            end
        end
        if not stripped then
            break
        end
    end
    return vim.trim(text)
end

--- Deterministic fallback detail for a tool with no `row_detail`/`inline_text`
--- answer: the fixed core keys first, then the other common string keys, then
--- the alphabetically first string-array argument. Sorted keys only — never
--- raw `pairs` order, which would reshuffle between calls.
---@param tool_input table
---@return string?
local function fallback_row_detail(tool_input)
    for _, key in ipairs({
        "path",
        "file_path",
        "command",
        "cmd",
        "pattern",
        "query",
        "url",
        "title",
        "name",
        "text",
        "id",
    }) do
        local value = tool_input[key]
        if type(value) == "string" and vim.trim(value) ~= "" then
            return M.flatten_line(value)
        end
    end
    local keys = {} ---@type string[]
    for key in pairs(tool_input) do
        if type(key) == "string" then
            keys[#keys + 1] = key
        end
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
        local value = tool_input[key]
        if type(value) == "table" then
            local items = detail_string_items(value)
            if #items > 0 then
                local line = items[1]
                if #items > 1 then
                    line = line .. " · …(+" .. (#items - 1) .. ")"
                end
                return line
            end
        end
    end
    return nil
end

--- One-line detail of a tool call (read path, bash command, grep pattern), or
--- nil when the tool has nothing worth a row.
---
--- Priority: the `edit`/`write` path special case, then the renderer's
--- buffer-free `row_detail` (core parameters, RPC name untouched), then its
--- `inline_text` — the same string the classic inline row shows — so the quiet
--- renderer never invents a second vocabulary for a tool. Fixed/arrays keys
--- cover tools with neither hook.
---@param tool_name string
---@param tool_input? table tool call arguments
---@param base? string session cwd used to shorten edit/write paths
---@return string? detail
function M.tool_row_detail(tool_name, tool_input, base)
    if type(tool_input) ~= "table" then
        return nil
    end
    if tool_name == "edit" or tool_name == "write" then
        local path = tool_input.path
        if type(path) ~= "string" or vim.trim(path) == "" then
            path = tool_input.file_path
        end
        if type(path) == "string" and vim.trim(path) ~= "" then
            local base_opt = (type(base) == "string" and base ~= "") and base or nil
            return M.flatten_line(Path.display(path, { base = base_opt }))
        end
    end
    local renderer = M.get_renderer(tool_name)
    if renderer and type(renderer.row_detail) == "function" then
        local ok, detail = pcall(renderer.row_detail, tool_input, base)
        if ok and type(detail) == "string" and vim.trim(detail) ~= "" then
            return M.flatten_line(detail)
        end
    end
    if type(renderer.inline_text) == "function" then
        local ok, detail = pcall(renderer.inline_text, nil, tool_input)
        if ok and type(detail) == "string" and vim.trim(detail) ~= "" then
            return M.flatten_line(detail)
        end
    end
    return fallback_row_detail(tool_input)
end

return M
