--- completefunc fallback for @-mention and /command completion.
--- Triggered via <C-x><C-u> in the pi prompt buffer.

local M = {}

local Matcher = require("pi.completion")
local Icons = require("pi.icons")

--- Popup abbreviation for a file item: the glyph (only when `completion.icons`
--- is on), one space, then the display label without the glyph. `abbr`
--- overrides `word` in the popup, so insertion keeps the full path.
---@param path string
---@param kind "file"|"dir"
---@param item_ctx pi.CompletionItemCtx
---@return string
local function decorate(path, kind, item_ctx)
    if not Icons.enabled() then
        return item_ctx.label
    end
    return Icons.get(path, kind) .. " " .. item_ctx.label
end

--- Popup `kind` letter per item type, as documented under |complete-items|.
--- That list is v/f/m/t/d only and **none of it means "directory"**: `d` is
--- "#define or macro", which is what folder items used to be drawn as in the
--- popup. `f` ("function or method") is already taken by files, so directories
--- get `m` ("member of a struct or class") — the only remaining letter that
--- describes a container, i.e. an entry of the file tree that holds others.
--- Any of them is a stand-in (Vim has no folder kind); the point is that a
--- directory is never labelled a macro. `abbr`/`word`/`menu` are unaffected.
---@type table<"file"|"dir", string>
local kind_letter = { file = "f", dir = "m" }

---@param findstart integer
---@param base string
---@return integer|table[]
function M.completefunc(findstart, base)
    if findstart == 1 then
        local line = vim.api.nvim_get_current_line()
        local col = vim.fn.col(".") - 1

        -- Check for / at start of line (commands)
        local cursor_row = vim.fn.line(".")
        if cursor_row == 1 and line:byte(1) == 47 then -- /
            return 0
        end

        -- Check for @ (mentions)
        while col > 0 do
            col = col - 1
            local byte = line:byte(col + 1)
            if byte == 64 then -- @
                return col
            end
            if byte == 32 then -- space
                return -3
            end
        end
        return -3
    end

    -- /command completion
    if base:byte(1) == 47 then -- /
        local prefix = base:sub(2)
        return Matcher.complete_commands(prefix, function(cmd, _is_fuzzy)
            local detail = cmd.source
            if cmd.description then
                detail = detail .. ": " .. cmd.description
            end
            return { word = "/" .. cmd.name, kind = "c", menu = "[Pi]", info = detail }
        end)
    end

    -- @mention completion: dynamic providers first, then project files. No
    -- client-side sorting — Neovim preserves the returned order, and the
    -- matcher already puts directories first for a trailing-slash query.
    local prefix = base:sub(2) -- strip @
    local items = Matcher.complete_providers(prefix, function(provider)
        return { word = "@" .. provider.name, kind = "v", menu = "[Pi]", info = provider.description }
    end)
    vim.list_extend(
        items,
        Matcher.complete_files(prefix, function(path, kind, _is_fuzzy, item_ctx)
            -- `item_ctx` is always supplied by complete_files; the fallback keeps
            -- a directly-invoked callback (specs, embedding) from erroring.
            item_ctx = item_ctx or { dir_first = false, label = path, detail = nil }
            return {
                word = "@" .. path,
                abbr = decorate(path, kind, item_ctx),
                menu = item_ctx.detail and ("[Pi] " .. item_ctx.detail) or "[Pi]",
                kind = kind_letter[kind] or kind_letter.file,
            }
        end)
    )
    return items
end

return M
