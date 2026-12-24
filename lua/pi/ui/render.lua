--- Optional markdown rendering for the chat history via render-markdown.nvim.
--
-- pi.nvim's built-in rendering ("builtin") draws agent prose with treesitter
-- markdown highlights plus custom extmarks for tables, labels and tool blocks.
-- When `opts.render.engine = "render-markdown"`, pi additionally lets
-- render-markdown.nvim render the history buffer (headings, lists, code-block
-- chrome, links, ...) for a richer presentation.
--
-- render-markdown is an OPTIONAL dependency: pi never hard-requires it. If the
-- engine is requested but the plugin is missing, pi warns once and falls back
-- to builtin rendering. The user's own render-markdown configuration is left
-- untouched — pi only appends its history filetype to the active file_types.

local M = {}

local Config = require("pi.config")
local Ft = require("pi.filetypes")

local warned_missing = false

--- The `conceal_lines` metadata directive: the only thing pi strips.
---@type string
local CONCEAL_LINES_DIRECTIVE = '(#set! conceal_lines "")'

--- Buffers with the `on_bytes` takeover hook installed (see M.attach_history).
---@type table<integer, boolean>
local attached = {}
--- The highlighter object pi created for a history buffer, per buffer.
---
-- Holding the object (rather than a boolean) makes "is the live highlighter
-- still mine?" an identity check on public return values: O(1), no probing of
-- highlighter internals.
---@type table<integer, table>
local owned = {}

--- Read the highlight query `lang` currently resolves to, minus every
--- `conceal_lines` directive.
---
-- Files are concatenated the way `vim.treesitter.query.get()` concatenates them
-- (`read_query_files` joins with ''), so the result is that same query with one
-- directive removed. Anything render-markdown already disabled stays disabled:
-- its pattern ids refer to the same file order, which is preserved here.
---@param lang string
---@return string? text nil when the query cannot be read
local function query_without_conceal_lines(lang)
    local ok, files = pcall(vim.treesitter.query.get_files, lang, "highlights")
    if not ok or type(files) ~= "table" or #files == 0 then
        return nil
    end
    local parts = {}
    for _, file in ipairs(files) do
        local fh = io.open(file, "r")
        if not fh then
            return nil
        end
        local text = fh:read("*a")
        fh:close()
        if not text then
            return nil
        end
        local out, i = {}, 1
        while true do
            local a = text:find(CONCEAL_LINES_DIRECTIVE, i, true)
            if not a then
                out[#out + 1] = text:sub(i)
                break
            end
            out[#out + 1] = text:sub(i, a - 1)
            i = a + #CONCEAL_LINES_DIRECTIVE
        end
        parts[#parts + 1] = table.concat(out)
    end
    return table.concat(parts, "")
end

--- The treesitter highlighter currently attached to `buf`, if any.
---@param buf integer
---@return table? highlighter
local function active_highlighter(buf)
    local ok, ts_hl = pcall(require, "vim.treesitter.highlighter")
    if not ok or type(ts_hl.active) ~= "table" then
        return nil
    end
    return ts_hl.active[buf]
end

--- Give the history buffer a highlighter whose query carries no `conceal_lines`.
---
-- Why this exists (issue #137, adaptation in #148): with a markdown
-- `conceal_lines` directive present, Neovim re-parses every *visible* row on
-- each redraw (`decor_conceal_line` -> `_on_conceal_line`: one
-- `tree:parse({row,row+1})` plus a highlight query per row) and wipes its memo
-- on every buffer change. Streaming into a late-session history buffer
-- therefore re-parsed the visible window per flush (~132 ms on a 9000-line
-- fixture here). render-markdown already disables those two patterns through
-- public API when it attaches, but the highlighter's `has_conceal_line` memo
-- stays stale, so the pass keeps running and produces nothing.
--
-- How: pi takes ownership of the highlighter for this one buffer and passes an
-- explicit query with the directive removed. `vim.treesitter.start` is just
-- `get_parser` + `highlighter.new(parser)`, and `new` accepts
-- `{ queries = { [lang] = text } }` (documented option, same code in 0.12 and
-- 0.13). No private field is read or written, so a highlighter that renames its
-- internals cannot silently drop us back to a slow editor — and the geometry is
-- unchanged, because render-markdown's code-block folding comes from its own
-- marks, not from this pass.
--
-- When a third party (a `FileType *` hook, nvim-treesitter) already started a
-- highlighter, `start`/`stop` is the arbitration: the armed one is stopped and
-- replaced, so the buffer never keeps a `conceal_lines` highlighter.
--
-- Returns false when no query or no parser is available (never an error): a
-- buffer somebody else keeps highlighting is exactly the old behaviour.
---@param buf integer
---@return boolean owned
function M.own_history_highlighter(buf)
    if not vim.api.nvim_buf_is_valid(buf) then
        return false
    end
    local hl = active_highlighter(buf)
    if not hl then
        -- Nothing to own. pi never starts a highlighter by itself (the builtin
        -- engine renders without one, and starting it would be a behaviour
        -- change), so a buffer with no highlighter is already as cheap as it
        -- gets. attach_history retries after render-markdown's first pass,
        -- which is when a third party's FileType hook usually lands.
        return false
    end
    if owned[buf] == hl then
        return true
    end
    local text = query_without_conceal_lines("markdown")
    if not text then
        return false
    end
    local ok_start, created = pcall(function()
        -- Someone else's highlighter is running (a `FileType *` hook,
        -- nvim-treesitter, a stale one from before): replace it. `stop` is the
        -- public way to drop it, and the barrier that keeps a mid-flight
        -- callback from resurrecting the old object.
        vim.treesitter.stop(buf)
        local parser = vim.treesitter.get_parser(buf, "markdown")
        if not parser then
            error("no markdown parser for buffer " .. buf)
        end
        return require("vim.treesitter.highlighter").new(parser, { queries = { markdown = text } })
    end)
    if not ok_start or type(created) ~= "table" then
        return false
    end
    owned[buf] = created
    return true
end

---@return string engine "builtin"|"render-markdown"
function M.engine()
    local render = Config.options.render
    return (render and render.engine) or "builtin"
end

--- Make render-markdown available and responsible for the history filetype,
--- without clobbering any configuration the user already applied.
---@return boolean ok whether render-markdown is usable
local function ensure_render_markdown()
    -- If a plugin manager (lazy.nvim) owns render-markdown but hasn't loaded it
    -- yet (e.g. gated on ft), force-load it so its module and plugin/ exist.
    if package.loaded["render-markdown"] == nil then
        local ok_lazy, lazy = pcall(require, "lazy")
        if ok_lazy then
            pcall(lazy.load, { plugins = { "render-markdown.nvim" } })
        end
    end

    local ok, rm = pcall(require, "render-markdown")
    if not ok then
        if not warned_missing then
            warned_missing = true
            vim.notify(
                "pi.nvim: render.engine = 'render-markdown' but render-markdown.nvim is not installed; "
                    .. "falling back to builtin rendering.",
                vim.log.levels.WARN,
                { title = "π" }
            )
        end
        return false
    end

    -- Register pi's history filetype. If render-markdown is already set up we
    -- extend its live file_types list (preserving the user's config); otherwise
    -- run a minimal setup so the filetype is handled.
    local state = require("render-markdown.state")
    if type(state.file_types) == "table" then
        if not vim.tbl_contains(state.file_types, Ft.history) then
            table.insert(state.file_types, Ft.history)
        end
    else
        rm.setup({ file_types = { "markdown", Ft.history } })
    end
    return true
end

--- Turn off Neovim's per-row `conceal_lines` re-highlight pass on a buffer.
---
-- Historical entry point, kept for callers and specs: it now removes the pass
-- by giving the buffer a highlighter whose query carries no `conceal_lines`
-- (M.own_history_highlighter) instead of flipping a private highlighter field.
---@param buf integer
---@return "applied"|"no-highlighter"|"unsupported"
function M.disable_conceal_line_rehighlight(buf)
    if not vim.api.nvim_buf_is_valid(buf) then
        return "no-highlighter"
    end
    if not active_highlighter(buf) then
        return "no-highlighter"
    end
    if M.own_history_highlighter(buf) then
        return "applied"
    end
    -- The buffer already carries an unarmed highlighter; nothing to do.
    return owned[buf] == active_highlighter(buf) and "applied" or "unsupported"
end

--- Attach the configured render engine to a freshly created history buffer.
--- No-op for the builtin engine.
---@param buf integer
function M.attach_history(buf)
    if M.engine() ~= "render-markdown" then
        return
    end
    if not ensure_render_markdown() then
        return
    end

    -- render-markdown auto-attaches via its FileType autocmd once the history
    -- filetype is registered above. Attach explicitly as well (idempotent) so
    -- buffers that predate registration are covered. pcall'd because this is an
    -- internal API that may move between versions; the FileType autocmd remains
    -- the primary, version-stable attach path.
    --
    -- From here render-markdown drives rendering itself through its standard
    -- TextChanged/CursorMoved hooks (the same mechanism codecompanion.nvim
    -- relies on for streamed chat buffers): pi's writes toggle 'modifiable' and
    -- fire TextChanged, which render-markdown re-renders in response to.
    vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        local ok, manager = pcall(require, "render-markdown.core.manager")
        if ok then
            pcall(manager.attach, buf)
        end
        -- The highlighter usually appears only after this first render pass.
        M.own_history_highlighter(buf)
    end)

    -- Independent of render-markdown's own attach: a third party's
    -- `FileType *` hook (nvim-treesitter, NvChad, ...) may start a highlighter
    -- that still carries `conceal_lines`. Owning the highlighter here removes
    -- the pass up front; `on_bytes` re-asserts on a later edit, because that is
    -- the point where a `FileType`-driven restart or a parse can arm it again
    -- and a change always lands before the redraw that pays for the pass.
    -- `on_bytes` rather than TextChanged: TextChanged fires *after* that
    -- redraw, one full pass too late (measured).
    M.own_history_highlighter(buf)
    if not attached[buf] then
        attached[buf] = true
        local ok_attach = pcall(vim.api.nvim_buf_attach, buf, false, {
            on_bytes = function()
                M.own_history_highlighter(buf)
            end,
            on_detach = function()
                attached[buf] = nil
            end,
            on_reload = function()
                attached[buf] = nil
            end,
        })
        if not ok_attach then
            attached[buf] = nil
        end
    end
end

---@return any? manager the render-markdown core manager, if usable
local function rm_manager()
    local ok, manager = pcall(require, "render-markdown.core.manager")
    return ok and manager or nil
end

--- Pause render-markdown rendering for the history buffer.
---
-- render-markdown re-renders the whole buffer on every TextChanged. During a
-- session replay pi makes hundreds of buffer edits, so leaving it active makes
-- each edit re-parse the growing buffer — O(n^2) overall, which hangs loading
-- of large sessions. Disabling the buffer makes render-markdown's autocmds bail
-- out cheaply until resume_history() re-enables and renders once.
---@param buf integer
function M.pause_history(buf)
    if M.engine() ~= "render-markdown" or not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    local manager = rm_manager()
    if manager then
        pcall(manager.set_buf, buf, false)
    end
end

--- Re-enable render-markdown for the history buffer and render it once.
---
-- The re-enable is deferred one scheduler tick: replay applies its buffer edits
-- via vim.schedule(), and set_replaying(false) runs synchronously right after
-- the replay loop — i.e. *before* those edits land. Re-enabling immediately
-- would let every still-queued edit re-render the whole buffer again. Deferring
-- puts the re-enable after the pending edits, so rendering happens once.
---@param buf integer
function M.resume_history(buf)
    if M.engine() ~= "render-markdown" or not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        local manager = rm_manager()
        if manager then
            -- set_buf(buf, true) re-enables and triggers a single full render.
            pcall(manager.set_buf, buf, true)
        end
    end)
end

--- Reset module state (used by tests).
function M._reset()
    warned_missing = false
    attached = {}
    owned = {}
end

return M
