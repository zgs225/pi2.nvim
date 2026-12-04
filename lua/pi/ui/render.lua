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

--- Buffers with a change watcher installed (see M.attach_history).
---@type table<integer, boolean>
local attached = {}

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
-- When a treesitter highlighter is attached and its language's highlight query
-- carries `conceal_lines`, Neovim re-parses every *visible* row on each redraw
-- (`decor_conceal_line` -> `_on_conceal_line`: one `tree:parse({row,row+1})` plus
-- a full highlight query per row), and it wipes its `_conceal_checked` memo on
-- every buffer change. While pi streams into a large markdown history buffer
-- that means every flush re-parses every visible row: ~200 ms per flush on a
-- 2 MB session, against ~19 ms with the pass off.
--
-- The conceal extmarks themselves are created in `on_range_impl` and are *not*
-- gated by this flag; render-markdown's code-block folding comes from its own
-- marks. So the rendered result is unchanged (identical `nvim_win_text_height`,
-- 18126 screen rows both ways) and only the wasted pass disappears.
--
-- `_conceal_line` is a private field: a future Neovim may rename it. That
-- degrades to `"unsupported"` instead of silently exploding, and the pinning
-- spec in tests/ turns the change into a red CI run rather than a slow editor.
-- Issue #137.
---@param buf integer
---@return "applied"|"no-highlighter"|"unsupported"
function M.disable_conceal_line_rehighlight(buf)
    if not vim.api.nvim_buf_is_valid(buf) then
        return "no-highlighter"
    end
    local ok, ts_hl = pcall(require, "vim.treesitter.highlighter")
    local hl = ok and ts_hl.active and ts_hl.active[buf] or nil
    if not hl then
        return "no-highlighter"
    end
    if type(hl._conceal_line) ~= "boolean" then
        return "unsupported"
    end
    hl._conceal_line = false
    hl._conceal_checked = {}
    return "applied"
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
        M.disable_conceal_line_rehighlight(buf)
    end)

    -- Independent of render-markdown's own attach: keep Neovim's per-row
    -- conceal_lines pass off for this buffer. Re-asserted on every buffer
    -- change because a parse can re-enable the flag, and a change always lands
    -- before the redraw that pays for the pass. `on_bytes` rather than
    -- TextChanged: TextChanged fires *after* that redraw, one full pass too
    -- late (measured).
    M.disable_conceal_line_rehighlight(buf)
    if not attached[buf] then
        attached[buf] = true
        local ok_attach = pcall(vim.api.nvim_buf_attach, buf, false, {
            on_bytes = function()
                M.disable_conceal_line_rehighlight(buf)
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
end

return M
