--- Presentation helpers for loop history (pure Lua, zero I/O).
---
--- Every function in this module is a pure transform over strings: nothing is
--- read, written, required or scheduled at module load, and no call touches the
--- filesystem. `display_width` prefers Vim's `strdisplaywidth` when available
--- and falls back to a UTF-8 codepoint count otherwise.

local M = {}

-- ---------------------------------------------------------------------------
-- Small pure helpers
-- ---------------------------------------------------------------------------

---@param text any
---@return string
local function as_text(text)
    if type(text) == "string" then
        return text
    end
    if text == nil then
        return ""
    end
    return tostring(text)
end

---@param text string
---@return string
local function trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Split `text` into UTF-8 codepoint byte slices without depending on the
--- Lua 5.3 `utf8` library. Invalid bytes stay single-byte chunks so malformed
--- input never loops forever or throws.
---@param text string
---@return string[]
local function utf8_chunks(text)
    ---@type string[]
    local chunks = {}
    local i = 1
    local n = #text
    while i <= n do
        local b = text:byte(i)
        local len = 1
        if b >= 0xC2 and b <= 0xDF then
            len = 2
        elseif b >= 0xE0 and b <= 0xEF then
            len = 3
        elseif b >= 0xF0 and b <= 0xF4 then
            len = 4
        end
        if len > 1 then
            if i + len - 1 > n then
                len = 1
            else
                for j = 1, len - 1 do
                    local cb = text:byte(i + j)
                    if not cb or cb < 0x80 or cb > 0xBF then
                        len = 1
                        break
                    end
                end
            end
        end
        chunks[#chunks + 1] = text:sub(i, i + len - 1)
        i = i + len
    end
    return chunks
end

--- Remove ANSI CSI/OSC/charset escape sequences.
---@param text string
---@return string
local function strip_ansi(text)
    text = text:gsub("\27%][^\27]*\27\\", "")
    text = text:gsub("\27%][^\7]*\7", "")
    text = text:gsub("\27%[[0-?]*[ -/]*[@-~]", "")
    text = text:gsub("\27[()][0-9A-Za-z]", "")
    text = text:gsub("\27[@-_]", "")
    return text
end

--- Remove ANSI sequences and control characters, normalizing line endings.
--- Tabs become spaces and lone CRs become LFs; newlines are kept.
---@param text string
---@return string
local function strip_controls(text)
    text = strip_ansi(text)
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    text = text:gsub("\t", " ")
    text = text:gsub("[%z\1-\8\11\12\14-\31\127]", "")
    return text
end

---@param line string
---@return boolean
local function is_hrule(line)
    local compact = line:gsub("%s+", "")
    if #compact < 3 or not compact:match("^[%-%*_]+$") then
        return false
    end
    return true
end

---@param line string
---@return boolean
local function is_separator_line(line)
    local compact = line:gsub("%s+", "")
    if compact == "" then
        return false
    end
    if not compact:match("^[%-%*_=~]+$") then
        return false
    end
    return M.display_width(compact) >= 3
end

-- ---------------------------------------------------------------------------
-- Inline Markdown flattening
-- ---------------------------------------------------------------------------

---@param line string
---@return string
local function strip_links(line)
    local previous
    local passes = 0
    repeat
        previous = line
        line = line:gsub("!?%[([^%[%]]*)%]%b()", function(label)
            return label
        end)
        passes = passes + 1
    until line == previous or passes >= 4
    return line
end

---@param line string
---@return string
local function strip_code_spans(line)
    local previous
    local passes = 0
    repeat
        previous = line
        line = line:gsub("`+([^`]+)`+", function(body)
            return body
        end)
        passes = passes + 1
    until line == previous or passes >= 3
    return line
end

---@class pi.LoopPresentRule
---@field pattern string
---@field replacement string

--- Emphasis rules, applied repeatedly until stable. Single `*`, `_` and `__`
--- require non-word boundaries so snake_case identifiers and arithmetic like
--- `2*3*4` are left alone.
---@type pi.LoopPresentRule[]
local EMPHASIS_RULES = {
    { pattern = "~~([^~%s][^~]-[^~%s])~~", replacement = "%1" },
    { pattern = "~~([^~%s])~~", replacement = "%1" },
    { pattern = "%*%*([^*%s][^*]-[^*%s])%*%*", replacement = "%1" },
    { pattern = "%*%*([^*%s])%*%*", replacement = "%1" },
    { pattern = "([^%w_])__([^_%s][^_]-[^_%s])__([^%w_])", replacement = "%1%2%3" },
    { pattern = "([^%w_])__([^_%s])__([^%w_])", replacement = "%1%2%3" },
    { pattern = "([^%w_])_([^_%s][^_]-[^_%s])_([^%w_])", replacement = "%1%2%3" },
    { pattern = "([^%w_])_([^_%s])_([^%w_])", replacement = "%1%2%3" },
    { pattern = "([^%w_])%*([^%*%s][^%*]-[^%*%s])%*([^%w_])", replacement = "%1%2%3" },
    { pattern = "([^%w_])%*([^%*%s])%*([^%w_])", replacement = "%1%2%3" },
}

---@param text string
---@param rules pi.LoopPresentRule[]
---@return string
local function apply_rules(text, rules)
    local changed = true
    local passes = 0
    while changed and passes < 8 do
        changed = false
        passes = passes + 1
        for _, rule in ipairs(rules) do
            local padded = "\1" .. text .. "\1"
            local updated = padded:gsub(rule.pattern, rule.replacement)
            if updated ~= padded then
                text = updated:sub(2, -2)
                changed = true
            end
        end
    end
    return text
end

---@param line string
---@return string
local function strip_block_prefix(line)
    local trimmed = trim(line)
    if trimmed == "" then
        return ""
    end
    if trimmed:match("^```") or trimmed:match("^~~~") then
        return ""
    end
    local heading = trimmed:match("^#+%s+(.*)$")
    if heading then
        return heading
    end
    if trimmed:match("^#+$") then
        return ""
    end
    local quote = trimmed:match("^>%s?(.*)$")
    if quote then
        trimmed = trim(quote)
    end
    local unordered = trimmed:match("^[%-%*%+]%s+(.*)$")
    if unordered then
        return unordered
    end
    local bullet = trimmed:match("^•%s*(.*)$")
    if bullet then
        return bullet
    end
    local ordered = trimmed:match("^%d+[%.%)]%s+(.*)$")
    if ordered then
        return ordered
    end
    return trimmed
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Display width of `text`; prefers `vim.fn.strdisplaywidth` and falls back to
--- a UTF-8 codepoint count when Vim is unavailable or the call fails.
---@param text any
---@return integer
function M.display_width(text)
    if text == nil then
        return 0
    end
    local s = type(text) == "string" and text or tostring(text)
    if type(vim) == "table" and type(vim.fn) == "table" and type(vim.fn.strdisplaywidth) == "function" then
        local ok, width = pcall(vim.fn.strdisplaywidth, s)
        if ok and type(width) == "number" and width == width and width >= 0 then
            return math.floor(width)
        end
    end
    return #utf8_chunks(s)
end

--- Truncate `text` to at most `max_width` display columns without splitting a
--- UTF-8 character, appending `ellipsis` (default `…`) when truncated. The
--- ellipsis width is part of the budget. `max_width <= 0` returns "".
---@param text any
---@param max_width integer?
---@param ellipsis? string
---@return string
function M.truncate_width(text, max_width, ellipsis)
    local s = as_text(text)
    if type(max_width) ~= "number" or max_width ~= max_width or max_width <= 0 then
        return ""
    end
    if s == "" then
        return ""
    end
    if M.display_width(s) <= max_width then
        return s
    end
    local ell = ellipsis
    if ell == nil then
        ell = "…"
    else
        ell = as_text(ell)
    end
    local ell_width = M.display_width(ell)
    if ell_width > max_width then
        ell = ""
        ell_width = 0
    end
    local budget = max_width - ell_width
    local chunks = utf8_chunks(s)
    local lo = 0
    local hi = #chunks
    while lo < hi do
        local mid = math.floor((lo + hi + 1) / 2)
        local candidate = mid > 0 and table.concat(chunks, "", 1, mid) or ""
        if M.display_width(candidate) <= budget then
            lo = mid
        else
            hi = mid - 1
        end
    end
    local prefix = lo > 0 and table.concat(chunks, "", 1, lo) or ""
    return prefix .. ell
end

--- Flatten inline Markdown into readable plain text: strips ANSI/control
--- bytes, links/images to their labels, emphasis/strike/inline-code markers,
--- heading hashes and list/blockquote prefixes, and collapses whitespace.
---@param text any
---@return string
function M.clean_inline(text)
    local s = as_text(text)
    if s == "" then
        return ""
    end
    s = strip_controls(s)
    ---@type string[]
    local lines = {}
    for raw_line in (s .. "\n"):gmatch("(.-)\n") do
        local line = strip_block_prefix(raw_line)
        if line ~= "" then
            line = strip_links(line)
            line = strip_code_spans(line)
            line = apply_rules(line, EMPHASIS_RULES)
            line = trim(line)
            if line ~= "" then
                lines[#lines + 1] = line
            end
        end
    end
    local result = table.concat(lines, " ")
    result = result:gsub("%s+", " ")
    return trim(result)
end

--- Extract a one-line headline from the first meaningful assistant text line.
--- Skips blank lines, fence marker lines and horizontal rules. Returns nil when
--- nothing readable remains.
---@param text any
---@param max_width? integer
---@return string?
function M.headline(text, max_width)
    local s = as_text(text)
    if s == "" then
        return nil
    end
    local width = max_width
    if type(width) ~= "number" or width ~= width then
        width = 80
    end
    s = strip_controls(s)
    for raw_line in (s .. "\n"):gmatch("(.-)\n") do
        local line = trim(raw_line)
        if line ~= "" and not line:match("^```") and not line:match("^~~~") and not is_hrule(line) then
            local cleaned = M.clean_inline(line)
            if cleaned ~= "" then
                return M.truncate_width(cleaned, width)
            end
        end
    end
    return nil
end

--- Single-line excerpt of `text` (inline Markdown flattened, punctuation
--- kept), truncated to `max_width` display columns (default 240). Empty input
--- returns nil.
---@param text any
---@param max_width? integer
---@return string?
function M.excerpt(text, max_width)
    local cleaned = M.clean_inline(text)
    if cleaned == "" then
        return nil
    end
    local width = max_width
    if type(width) ~= "number" or width ~= width then
        width = 240
    end
    return M.truncate_width(cleaned, width)
end

---@param line string
---@param max_width integer
---@return string[]
local function wrap_line(line, max_width)
    ---@type string[]
    local lines = {}
    if line == "" or max_width <= 0 then
        return lines
    end
    local chunks = utf8_chunks(line)
    ---@type string[]
    local current = {}
    local current_width = 0
    for _, chunk in ipairs(chunks) do
        local w = M.display_width(chunk)
        if w < 0 then
            w = 0
        end
        if current_width > 0 and current_width + w > max_width then
            lines[#lines + 1] = table.concat(current)
            current = {}
            current_width = 0
        end
        current[#current + 1] = chunk
        current_width = current_width + w
    end
    if #current > 0 then
        lines[#lines + 1] = table.concat(current)
    end
    return lines
end

--- Readable multi-line preview for a console pane. Removes ANSI/control bytes
--- and fence marker lines (code content stays), strips heading hashes, keeps
--- list markers, flattens inline Markdown, wraps to `opts.max_width` display
--- columns (default 100) and caps at `opts.max_lines` lines (default 8), marking
--- overflow with a trailing `…` on the last line. Empty input returns "".
---@param text any
---@param opts? { max_width?: integer, max_lines?: integer }
---@return string
function M.report_preview(text, opts)
    local s = as_text(text)
    if s == "" then
        return ""
    end
    local max_width = 100
    local max_lines = 8
    if type(opts) == "table" then
        if type(opts.max_width) == "number" and opts.max_width == opts.max_width and opts.max_width > 0 then
            max_width = math.floor(opts.max_width)
        end
        if type(opts.max_lines) == "number" and opts.max_lines == opts.max_lines and opts.max_lines > 0 then
            max_lines = math.floor(opts.max_lines)
        end
    end
    if max_width <= 0 or max_lines <= 0 then
        return ""
    end
    s = strip_controls(s)
    ---@type string[]
    local output = {}
    for raw_line in (s .. "\n"):gmatch("(.-)\n") do
        local line = trim(raw_line)
        if line ~= "" and not line:match("^```") and not line:match("^~~~") then
            local prefix = nil
            local body = line
            local heading = body:match("^#+%s+(.*)$")
            if heading then
                body = heading
            elseif body:match("^#+$") then
                body = ""
            else
                local unordered, rest = body:match("^([%-%*%+])%s+(.*)$")
                if unordered then
                    prefix = "- "
                    body = rest
                else
                    local bullet_rest = body:match("^•%s*(.*)$")
                    if bullet_rest then
                        prefix = "• "
                        body = bullet_rest
                    else
                        local ordered, ordered_rest = body:match("^(%d+[%.%)])%s+(.*)$")
                        if ordered then
                            prefix = ordered .. " "
                            body = ordered_rest
                        end
                    end
                end
            end
            local cleaned = M.clean_inline(body)
            if cleaned ~= "" then
                local content = prefix and (prefix .. cleaned) or cleaned
                for _, wrapped in ipairs(wrap_line(content, max_width)) do
                    local trimmed = trim(wrapped)
                    if trimmed ~= "" then
                        output[#output + 1] = trimmed
                    end
                end
            end
        end
    end
    if #output == 0 then
        return ""
    end
    if #output > max_lines then
        ---@type string[]
        local kept = {}
        for i = 1, max_lines - 1 do
            kept[#kept + 1] = output[i]
        end
        local last = output[max_lines]
        local ell = "…"
        local ell_width = M.display_width(ell)
        if max_width <= ell_width then
            last = ell
        else
            last = M.truncate_width(last, max_width - ell_width, "") .. ell
        end
        kept[#kept + 1] = last
        output = kept
    end
    local result = table.concat(output, "\n")
    result = result:gsub("^%s+", ""):gsub("%s+$", "")
    return result
end

--- Option tokens accepted at the start of a `/loop` invocation.
---@type string[]
local LOOP_OPTION_PREFIXES = {
    "max=",
    "for=",
    "until=",
    "cron=",
    "at=",
    "tz=",
    "pace=",
    "context=",
    "duration=",
    "interval=",
}

--- `/loop` management subcommands that carry no task text.
---@type table<string, boolean>
local LOOP_SUBCOMMANDS = {
    start = true,
    status = true,
    list = true,
    pause = true,
    resume = true,
    run = true,
    stop = true,
}

---@param line string
---@return boolean
local function is_metadata_line(line)
    if is_separator_line(line) then
        return true
    end
    if line:match("^context%s*[=:]") and (not line:match("%s") or line:match("^context%s*[=:]%s*%S+$")) then
        return true
    end
    if line:match("^workspace%s*:") then
        return true
    end
    if line:match("^until%s*:") then
        return true
    end
    if line:match("^Loop%s+[%w]+%s+.-%s+iteration%s+%d+") then
        return true
    end
    if line:match("^This round runs in a fresh context") then
        return true
    end
    return false
end

---@param s string
---@param pos integer
---@param prefix string
---@return integer
local function skip_option_value(s, pos, prefix)
    local i = pos + #prefix
    local n = #s
    if i > n then
        return i
    end
    local quote = s:sub(i, i)
    if quote == '"' or quote == "'" then
        i = i + 1
        while i <= n do
            local c = s:sub(i, i)
            if c == "\\" then
                i = i + 2
            elseif c == quote then
                i = i + 1
                break
            else
                i = i + 1
            end
        end
        return i
    end
    local word = s:sub(i):match("^%S+") or ""
    return i + #word
end

--- Strip a leading `/loop` and conservative leading schedule/option tokens.
---@param line string
---@return string
local function strip_loop_prefix(line)
    local trimmed = trim(line)
    if trimmed ~= "/loop" and not trimmed:match("^/loop%s") then
        return trimmed
    end
    local rest = trimmed == "/loop" and "" or trimmed:sub(6)
    local n = #rest
    local pos = 1
    while pos <= n and (rest:sub(pos, pos) == " " or rest:sub(pos, pos) == "\t") do
        pos = pos + 1
    end
    while pos <= n do
        local slice = rest:sub(pos)
        local matched_prefix = nil
        for _, prefix in ipairs(LOOP_OPTION_PREFIXES) do
            if slice:sub(1, #prefix) == prefix then
                matched_prefix = prefix
                break
            end
        end
        if matched_prefix then
            pos = skip_option_value(rest, pos, matched_prefix)
        else
            local word = slice:match("^%S+") or ""
            if word == "" then
                break
            end
            if LOOP_SUBCOMMANDS[word] then
                pos = pos + #word
            elseif word:match("^%d+%.?%d*[smhd]$") or word:match("^%.%d+[smhd]$") then
                pos = pos + #word
            else
                break
            end
        end
        while pos <= n and (rest:sub(pos, pos) == " " or rest:sub(pos, pos) == "\t") do
            pos = pos + 1
        end
    end
    return trim(rest:sub(pos))
end

--- Extract a task title from a loop prompt: first meaningful non-empty line,
--- skipping blank/separator/metadata lines, stripping `/loop` prefixes and
--- conservative leading schedule/option tokens, then cleaning inline Markdown.
--- Truncates to `max_width` display columns (default 48); returns "Fresh loop"
--- when nothing readable remains.
---@param prompt any
---@param max_width? integer
---@return string
function M.title_from_prompt(prompt, max_width)
    local width = max_width
    if type(width) ~= "number" or width ~= width then
        width = 48
    end
    local s = strip_controls(as_text(prompt))
    for raw_line in (s .. "\n"):gmatch("(.-)\n") do
        local line = trim(raw_line)
        if line ~= "" and not is_separator_line(line) and not is_metadata_line(line) then
            if line == "/loop" or line:match("^/loop%s") then
                line = strip_loop_prefix(line)
            end
            local cleaned = M.clean_inline(line)
            if cleaned ~= "" then
                local out = M.truncate_width(cleaned, width)
                if out ~= "" then
                    return out
                end
            end
        end
    end
    return "Fresh loop"
end

--- Human-readable duration for non-negative milliseconds:
--- `<60s` -> `Ns`, `<1h` -> `Nm`, `<1d` -> `NhMm` (or `Nh`), `>=1d` -> `NdNh`
--- (or `Nd`). Negative or invalid input is treated as `0s`.
---@param ms any
---@return string
function M.format_duration(ms)
    if type(ms) ~= "number" or ms ~= ms or ms == math.huge or ms == -math.huge or ms < 0 then
        return "0s"
    end
    if ms < 60000 then
        return string.format("%ds", math.floor(ms / 1000))
    end
    if ms < 3600000 then
        return string.format("%dm", math.floor(ms / 60000))
    end
    if ms < 86400000 then
        local hours = math.floor(ms / 3600000)
        local minutes = math.floor((ms % 3600000) / 60000)
        if minutes == 0 then
            return string.format("%dh", hours)
        end
        return string.format("%dh%dm", hours, minutes)
    end
    local days = math.floor(ms / 86400000)
    local hours = math.floor((ms % 86400000) / 3600000)
    if hours == 0 then
        return string.format("%dd", days)
    end
    return string.format("%dd%dh", days, hours)
end

--- Display label for a loop or round status.
---@param status any
---@return string
function M.status_label(status)
    if status == "completed" or status == "finished" then
        return "finished"
    end
    if status == "running" or status == "failed" or status == "aborted" or status == "interrupted" then
        return status
    end
    return tostring(status or "unknown")
end

return M
