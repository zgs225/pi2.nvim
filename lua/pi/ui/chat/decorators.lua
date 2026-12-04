--- Prompt buffer decoration: @-mention and /command highlighting.
---
--- A resolvable `@mention` gets up to two extmarks in one namespace: the
--- `PiMention` highlight over `@path` (with any `#L` range suffix), and — when
--- the compact label options are on — a label extmark over the path bytes only
--- that CONCEALS them (`conceal = ""`) and inserts a glyph plus the shortest
--- unique trailing path (`pi/init.lua` instead of `lua/pi/init.lua`) as inline
--- virtual text. Concealing is what makes this work: the original cells collapse
--- (at `conceallevel=2` their width is 0) and the label is inserted in their
--- place, so the line gets SHORTER instead of carrying a blank padded hole. The
--- `@` and any `#L…` suffix stay outside the concealed range and keep the
--- `PiMention` highlight.
---
--- Conceal only happens at `conceallevel >= 2` in the window showing the prompt
--- (the π windows set it), so below that no label is drawn at all: without
--- conceal the label would be ADDED next to the still-visible path and every
--- mention would read twice. The buffer text itself is untouched —
--- `Prompt:text()`, mention expansion and yanks still see the real path.

local M = {}

local CommandsCache = require("pi.cache.commands")

local ns = vim.api.nvim_create_namespace("pi-prompt-decorators")

--- One resolved mention: where it sits and what it points at.
---@class pi.PromptMention
---@field row integer 0-based row of the mention
---@field col integer 0-based byte column of the first path byte (just past the "@")
---@field end_col integer exclusive 0-based byte column of the path end
---@field path string mentioned path, without the "@" and without a `#L…` range suffix
---@field kind "file"|"dir" resolved kind, from a trailing "/" or `pi.cache.files.exists`

--- Workspace cwd of the current tab's session (nil = Neovim's cwd).
---
--- A mention is workspace-relative, so the existence check must look in the
--- session's cwd (a worktree session's files are not under Neovim's cwd).
--- Resolved lazily and defensively so decorating never fails when the session
--- layer is unavailable.
---@return string?
local function session_cwd()
    local ok, manager = pcall(require, "pi.sessions.manager")
    if not ok or type(manager) ~= "table" or type(manager.get) ~= "function" then
        return nil
    end
    local ok_get, session = pcall(manager.get)
    if not ok_get or type(session) ~= "table" then
        return nil
    end
    local cwd = session.cwd
    return type(cwd) == "string" and cwd ~= "" and cwd or nil
end

--- Parse mention ref, stripping optional #L range suffix.
---@param ref string
---@return string path
local function parse_path(ref)
    local path = ref:match("^(.-)#L%d+%-?%d*$")
    return path or ref
end

--- Cursor of the window displaying `buf`, or nil when it is not displayed.
---
--- Guarded with pcall: the buffer may be in no window at all (headless specs)
--- and the window can disappear between the two calls.
---@param buf integer
---@return integer? row 0-based
---@return integer? col 0-based byte column
local function cursor_in(buf)
    local ok_win, win = pcall(vim.fn.bufwinid, buf)
    if not ok_win or type(win) ~= "number" or win < 0 then
        return nil, nil
    end
    local ok_pos, pos = pcall(vim.api.nvim_win_get_cursor, win)
    if not ok_pos or type(pos) ~= "table" then
        return nil, nil
    end
    return pos[1] - 1, pos[2]
end

--- Conceal level in effect for `buf`.
---
--- Concealing an extmark range needs `conceallevel >= 2` in the window showing
--- the buffer, so the label is only correct when that window says so. Read
--- defensively: `bufwinid` and the window option are both wrapped in pcall (the
--- buffer may be in no window at all, and the window can disappear between the
--- two calls), and a buffer in no window falls back to the global value — there
--- is no window to ask, and the fallback keeps a headless spec meaningful.
---@param buf integer
---@return integer level 0..3
local function conceal_level(buf)
    local ok_win, win = pcall(vim.fn.bufwinid, buf)
    if ok_win and type(win) == "number" and win > 0 then
        local ok, level = pcall(function()
            return vim.wo[win].conceallevel
        end)
        if ok and type(level) == "number" then
            return level
        end
    end
    return vim.o.conceallevel
end

--- Virtual text chunks for one label, or nil when it would not fit.
---
--- The glyph chunk comes first when `completion.icons` is on; without it the
--- label chunk is first and carries no leading space. No padding is ever added
--- — the concealed path supplies the removed width, so a label WIDER than the
--- path it replaces would grow the line: that case is refused, and the caller
--- leaves the plain `PiMention` highlight standing over the raw path.
---@param path string
---@param kind "file"|"dir"
---@param label string compact label for the path
---@return table[]? virt_text chunks
local function label_chunks(path, kind, label)
    local chunks = {}
    local used
    local glyph, glyph_hl
    local Icons = require("pi.icons")
    if Icons.enabled() then
        glyph, glyph_hl = Icons.get(path, kind)
    end
    if type(glyph) == "string" and glyph ~= "" then
        chunks[#chunks + 1] = { glyph, glyph_hl }
        chunks[#chunks + 1] = { " " .. label, "PiMention" }
        used = vim.fn.strdisplaywidth(glyph) + 1 + vim.fn.strdisplaywidth(label)
    else
        chunks[#chunks + 1] = { label, "PiMention" }
        used = vim.fn.strdisplaywidth(label)
    end
    if used > vim.fn.strdisplaywidth(path) then
        return nil
    end
    return chunks
end

--- Add label extmarks for the resolved mentions of one pass.
---
--- Disambiguation runs over the mentions of THIS buffer only: their resolved
--- paths go through `pi.completion.labels` exactly once, so the labels are the
--- shortest unique trailing segments within the prompt (never the project file
--- list, which would cost a scan per keystroke).
---@param buf integer
---@param mentions pi.PromptMention[]
---@param cursor_row integer? 0-based row of the cursor, nil when unknown
---@param cursor_col integer? 0-based byte column of the cursor
local function decorate_labels(buf, mentions, cursor_row, cursor_col)
    ---@type table<string, true>
    local seen = {}
    ---@type string[]
    local paths = {}
    for _, mention in ipairs(mentions) do
        if not seen[mention.path] then
            seen[mention.path] = true
            paths[#paths + 1] = mention.path
        end
    end
    if #paths == 0 then
        return
    end

    -- The scope is every mention of the buffer, edited or not, so moving the
    -- cursor into one mention does not relabel its neighbours.
    local labels = require("pi.completion.labels").unique(paths)
    for _, mention in ipairs(mentions) do
        -- The mention under the cursor is being edited, so it keeps showing its
        -- real path. "Either end" of the covered range counts as inside.
        local editing = cursor_row == mention.row and cursor_col >= mention.col and cursor_col <= mention.end_col
        local info = labels[mention.path]
        if info and not editing then
            local chunks = label_chunks(mention.path, mention.kind, info.label)
            if chunks then
                -- Conceal the path bytes and insert the label in their place:
                -- `conceal = ""` collapses the original cells (0 width at
                -- conceallevel=2) and `virt_text_pos = "inline"` splices the
                -- label in, so the rest of the line closes up. The `@` and any
                -- `#L…` suffix sit outside this range and stay visible.
                vim.api.nvim_buf_set_extmark(buf, ns, mention.row, mention.col, {
                    end_col = mention.end_col,
                    conceal = "",
                    virt_text = chunks,
                    virt_text_pos = "inline",
                })
            end
        end
    end
end

--- Update mention and command extmarks for a buffer.
---@param buf integer
function M.update(buf)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

    -- /command highlight — first line, starting with /
    if lines[1] and lines[1]:byte(1) == 47 then -- /
        local cmd_token = lines[1]:match("^(/%S+)")
        if cmd_token then
            local name = cmd_token:sub(2)
            local matches = CommandsCache.match(name)
            for _, cmd in ipairs(matches) do
                if cmd.name == name then
                    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {
                        end_col = #cmd_token,
                        hl_group = "PiCommand",
                    })
                    break
                end
            end
        end
    end

    local completion = require("pi.config").options.completion or {}
    local labels_on = completion.prompt_labels ~= false and completion.compact_paths ~= false
    -- The label only makes sense where conceal actually happens. Below
    -- conceallevel=2 the path stays visible, so an inline label would be
    -- appended to it and every mention would read twice; draw nothing instead
    -- and let the plain `PiMention` highlight stand.
    if labels_on and conceal_level(buf) < 2 then
        labels_on = false
    end
    local cursor_row, cursor_col = nil, nil
    if labels_on then
        cursor_row, cursor_col = cursor_in(buf)
    end

    -- @mention highlights (+ the mentions the labels are built from)
    local FilesCache = require("pi.cache.files")
    local Mentions = require("pi.ui.chat.mentions")
    local Providers = require("pi.mention_providers")
    local cwd = session_cwd()
    ---@type pi.PromptMention[]
    local resolved = {}
    for row, line in ipairs(lines) do
        local col = 1
        while col <= #line do
            local start, finish, ref = line:find("@(%S+)", col)
            if not start then
                break
            end
            local clean = Mentions.strip_trailing(ref)
            finish = start + #clean -- adjust end to exclude punctuation
            local path = parse_path(clean)
            -- A provider mention (`@git-diff`, `@quickfix`, a user-registered
            -- one) is not a path: it keeps exactly the highlight it has always
            -- had, with no label and no slot in the label scope.
            local is_provider = Providers.has(path)
            local exists, is_dir = false, nil
            if not is_provider then
                exists, is_dir = FilesCache.exists(path, cwd)
            end
            if is_provider or exists then
                vim.api.nvim_buf_set_extmark(buf, ns, row - 1, start - 1, {
                    end_col = finish,
                    hl_group = "PiMention",
                })
                if labels_on and not is_provider then
                    resolved[#resolved + 1] = {
                        row = row - 1,
                        col = start,
                        end_col = start + #path,
                        path = path,
                        -- A trailing "/" settles it without any filesystem
                        -- work; otherwise the resolution already classified it.
                        kind = (path:sub(-1) == "/" or is_dir == true) and "dir" or "file",
                    }
                end
            end
            col = finish + 1
        end
    end

    if #resolved > 0 then
        decorate_labels(buf, resolved, cursor_row, cursor_col)
    end
end

--- Attach prompt buffer decoration (debounced on text and cursor changes).
---@param buf integer
function M.attach(buf)
    local timer = assert(vim.uv.new_timer())
    local DEBOUNCE_MS = 150

    -- CursorMoved/CursorMovedI are here for the labels: the mention the cursor
    -- sits in shows its real path, so moving in or out of a mention has to
    -- re-run the pass. Same debounce, so a motion costs one trailing update.
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "CursorMoved", "CursorMovedI" }, {
        buffer = buf,
        callback = function()
            timer:stop()
            timer:start(
                DEBOUNCE_MS,
                0,
                vim.schedule_wrap(function()
                    if vim.api.nvim_buf_is_valid(buf) then
                        M.update(buf)
                    end
                end)
            )
        end,
    })

    vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        once = true,
        callback = function()
            timer:stop()
            timer:close()
        end,
    })
end

return M
