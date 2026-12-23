--- blink.cmp completion source for @-mentions and /commands.
--- Register in blink config: module = "pi.completion.blink"

local Matcher = require("pi.completion")
local FilesCache = require("pi.cache.files")
local Icons = require("pi.icons")
local LoopArgs = require("pi.completion.loop_args")
local GoalArgs = require("pi.completion.goal_args")
local Kinds = vim.lsp.protocol.CompletionItemKind

--- Popup label and label detail for a file item: the glyph (only when
--- `completion.icons` is on), one space, then the display label without the
--- glyph, plus the compact-path prefix as `labelDetails.description`.
---@param path string
---@param kind "file"|"dir"
---@param item_ctx pi.CompletionItemCtx
---@return string label
---@return table labelDetails
local function decorate(path, kind, item_ctx)
    local label = item_ctx.label
    if Icons.enabled() then
        label = Icons.get(path, kind) .. " " .. label
    end
    return label, { description = item_ctx.detail or "" }
end

--- LSP kind for a path item. A directory must stay `Folder`, never `File`:
--- that is what blink's own path source emits (`sources/path/lib.lua`), and
--- blink resolves it to `appearance.kinds.Folder` for the popup glyph (and to
--- `sort.kind`'s bucket when that sort is configured).
---@param kind "file"|"dir"
---@return vim.lsp.protocol.CompletionItemKind
local function lsp_kind(kind)
    if kind == "dir" then
        return vim.lsp.protocol.CompletionItemKind.Folder
    end
    return vim.lsp.protocol.CompletionItemKind.File
end

---@type table<string, vim.lsp.protocol.CompletionItemKind>
local source_kinds = {
    extension = vim.lsp.protocol.CompletionItemKind.Event,
    prompt = vim.lsp.protocol.CompletionItemKind.Snippet,
    skill = vim.lsp.protocol.CompletionItemKind.Module,
    ["local"] = vim.lsp.protocol.CompletionItemKind.Keyword,
}

local source = {}

function source.new()
    return setmetatable({}, { __index = source })
end

function source:enabled()
    return FilesCache.is_pi_prompt_buf()
end

function source:get_trigger_characters()
    return { "@", "/", "." }
end

--- Walk backwards from cursor to find a trigger character.
---@param line string
---@param col integer cursor column (1-indexed byte)
---@param trigger integer byte value of trigger char
---@return integer? col 1-indexed position of the trigger char, or nil
local function find_trigger(line, col, trigger)
    for i = col, 1, -1 do
        local byte = line:byte(i)
        if byte == trigger then
            return i
        end
        if line:sub(i, i):match("%s") then
            return nil
        end
    end
    return nil
end

--- Explicit text edit replacing the trigger-to-cursor span with `new_text`.
---
--- blink normally guesses the edit range from `insertText` with a keyword
--- heuristic. A fuzzy hit can differ from the typed query before a non-keyword
--- byte (e.g. `@cliprox/` -> `@cli-proxy-api/values.yaml`), and blink then
--- fails to extend the range past `@`, replacing nothing and inserting the full
--- path beside the old prefix. Pinning the range to the trigger makes accept
--- replace exactly the text the source matched.
---@param new_text string
---@param trigger_col integer 1-indexed byte column of the `@` or `/` trigger
---@param ctx { cursor: integer[], line: string }
---@return lsp.TextEdit
local function text_edit_for(new_text, trigger_col, ctx)
    local row = ctx.cursor[1] - 1
    return {
        newText = new_text,
        range = {
            start = { line = row, character = trigger_col - 1 },
            ["end"] = { line = row, character = ctx.cursor[2] },
        },
    }
end

function source:get_completions(ctx, callback)
    local line = ctx.line
    local col = ctx.cursor[2]

    -- /loop and /goal argument completion first (line 1 only), so
    -- `/loop\t` and `/goal\t` reach it
    if ctx.cursor[1] == 1 then
        ---@type pi.LoopArgCompletion|pi.GoalArgCompletion|nil
        local completion = LoopArgs.complete(line:sub(1, col))
        if not completion then
            completion = GoalArgs.complete(line:sub(1, col))
        end
        if completion then
            local row = ctx.cursor[1] - 1
            local items = {}
            for idx, item in ipairs(completion.items) do
                local is_value = item.kind == "value" or item.kind == "duration" or item.kind == "loop"
                items[#items + 1] = {
                    label = item.label,
                    kind = is_value and Kinds.Value or Kinds.Keyword,
                    insertText = item.insert,
                    filterText = item.label,
                    textEdit = {
                        newText = item.insert,
                        range = {
                            start = { line = row, character = completion.start_col },
                            ["end"] = { line = row, character = col },
                        },
                    },
                    sortText = string.format("0%03d", idx) .. item.label,
                    score_offset = 0,
                    labelDetails = { description = item.description },
                }
            end
            callback({ items = items, is_incomplete_forward = true, is_incomplete_backward = true })
            return
        end
    end

    -- Try /command completion first — only at start of first line
    if ctx.cursor[1] == 1 then
        local slash_col = find_trigger(line, col, 47) -- /
        if slash_col and slash_col == 1 then
            local prefix = line:sub(2, col)
            local items = Matcher.complete_commands(prefix, function(cmd, is_fuzzy)
                local insert_text = "/" .. cmd.name
                return {
                    label = insert_text,
                    kind = source_kinds[cmd.source] or vim.lsp.protocol.CompletionItemKind.Function,
                    insertText = insert_text,
                    filterText = insert_text,
                    textEdit = text_edit_for(insert_text, slash_col, ctx),
                    sortText = (is_fuzzy and "1" or "0") .. cmd.name,
                    score_offset = is_fuzzy and -10 or 0,
                    labelDetails = { description = cmd.description or "" },
                }
            end)
            callback({ items = items, is_incomplete_forward = true, is_incomplete_backward = true })
            return
        end
    end

    -- @mention completion
    local at_col = find_trigger(line, col, 64) -- @
    if not at_col then
        callback({ items = {}, is_incomplete_forward = false, is_incomplete_backward = false })
        return
    end

    local prefix = line:sub(at_col + 1, col)

    -- Dynamic mention providers (@git-diff, @quickfix, …) come first.
    local items = Matcher.complete_providers(prefix, function(provider, is_fuzzy)
        local insert_text = "@" .. provider.name
        return {
            label = insert_text,
            kind = vim.lsp.protocol.CompletionItemKind.Reference,
            insertText = insert_text,
            filterText = insert_text,
            textEdit = text_edit_for(insert_text, at_col, ctx),
            sortText = (is_fuzzy and "1" or "0") .. provider.name,
            score_offset = is_fuzzy and -10 or 0,
            labelDetails = { description = provider.description },
        }
    end)

    local file_items = Matcher.complete_files(prefix, function(path, kind, is_fuzzy, item_ctx)
        -- `item_ctx` is always supplied by complete_files; the fallback keeps a
        -- directly-invoked callback (specs, embedding) from erroring.
        item_ctx = item_ctx or { dir_first = false, label = path, detail = nil }
        local label, label_details = decorate(path, kind, item_ctx)
        local insert_text = "@" .. path
        local text_edit = text_edit_for(insert_text, at_col, ctx)
        if is_fuzzy then
            -- Ranked hits keep the full path as label (no compact prefix) and
            -- sort behind every prefix item ("1" vs "0"). Inside that block
            -- sortText is a TIE-BREAK, not a rank order: blink's default
            -- `fuzzy.sorts = { "score", "sort_text" }` compares its own fuzzy
            -- score first and only looks at sortText when two scores are exactly
            -- equal, so this tail cannot reorder unequal scores. The returned
            -- order is fully honoured only by the built-in <C-x><C-u> popup
            -- (see omnifunc.lua), which keeps it as-is. In blink, `score_offset`
            -- is the only lever that reliably lifts items — hence the positive
            -- offset for `dir_first` directories below.
            -- sortText is compared lexicographically, so the tail is
            -- (99999 - score) as a fixed-width 6-digit zero-padded number:
            -- equal widths make lexicographic order equal numeric order. The
            -- clamp keeps it non-negative and exactly 6 digits wide — a raw
            -- score below 0 (or a missing one) clamps to 0, whose tail 099999
            -- therefore ties with every other clamped/zero score.
            local clamped = math.max(0, math.min(item_ctx.score or 0, 99999))
            return {
                label = label,
                kind = lsp_kind(kind),
                insertText = insert_text,
                filterText = insert_text,
                textEdit = text_edit,
                sortText = "1" .. string.format("%06d", 99999 - clamped) .. path,
                score_offset = -10,
                labelDetails = label_details,
            }
        end
        return {
            label = label,
            kind = lsp_kind(kind),
            insertText = insert_text,
            filterText = insert_text,
            textEdit = text_edit,
            sortText = "0" .. path,
            -- blink sorts by {'score', 'sort_text'} and score is
            -- match(keyword, filterText or label) + score_offset, so a positive
            -- offset is the only way to rank directories first; never "fix" it
            -- by reordering items.
            score_offset = (item_ctx.dir_first and kind == "dir") and 100 or nil,
            labelDetails = label_details,
        }
    end)
    vim.list_extend(items, file_items)

    callback({ items = items, is_incomplete_forward = true, is_incomplete_backward = true })
end

return source
