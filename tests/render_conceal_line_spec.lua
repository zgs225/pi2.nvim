-- conceal_lines pass: pi owns the history buffer's treesitter highlighter, with
-- a query that carries no `conceal_lines` directive.
--
-- nvim's treesitter highlighter runs a *second*, per-row pass for buffers whose
-- query carries `conceal_lines` metadata (`_on_conceal_line`, driven by the
-- redraw): it re-parses every visible row and re-runs the highlight query for
-- it, and it wipes its memo on every buffer change. While pi streams into a
-- large markdown history buffer that is the difference between a smooth scroll
-- and a stutter, and the history buffer does not need the pass: the folding
-- comes from render-markdown's own marks.
--
-- How pi removes it: `pi.ui.render.own_history_highlighter(buf)` gives the
-- buffer a highlighter whose query is the language's query with the
-- `conceal_lines` directive removed — `vim.treesitter.highlighter.new(parser,
-- { queries = { markdown = text } })`, i.e. what `vim.treesitter.start` does,
-- with an explicit query. **No private highlighter field is read or written**,
-- so a Neovim that renames or drops its internals cannot silently turn this
-- into a no-op.
--
-- The contract these specs pin, all on documented API:
--   1. the buffer ends up with an armed=false highlighter
--      (`query.has_conceal_line == false`, a documented Query field), while a
--      plain `vim.treesitter.start` on markdown gives `true`;
--   2. the geometry is unchanged (fence rows stay collapsed, same total
--      height), because render-markdown supplies the folding marks;
--   3. a later buffer change cannot bring an armed highlighter back.
--
-- render-markdown.nvim is an OPTIONAL test dependency: `tests/minimal_init.lua`
-- puts it on 'runtimepath' only when the checkout exists, and the specs that
-- need the engine degrade to `pending()` entries when it is absent. Children run
-- with `--noplugin` (plenary passes it), so this spec calls `manager.init()`
-- itself (G8) and drives everything through the public API (G9).
--
-- Geometry note: nvim installs the `conceal_lines` extmarks from a decoration
-- provider, and a decoration provider only runs when a window is actually
-- drawn. A headless editor draws nothing, so the geometry specs install the
-- very extmark nvim would install itself (one per fenced delimiter row,
-- `conceal_lines = ""`) and assert the geometry it produces is untouched by
-- the takeover. That is the user-visible contract — the folding is preserved —
-- without depending on render-markdown or on a real redraw.
--
-- G6 still applies: a unit assertion cannot prove the pixels. This file pins
-- the query contract and the *rendered row height*, not the look.

local Chat = require("pi.ui.chat")
local Config = require("pi.config")
local Render = require("pi.ui.render")

-- Tab id unique to this spec: `Prompt.new` / `History.new` delete stale buffers
-- whose name embeds the tab id, so reusing a real tab's id would clobber state.
local TAB = 1345

--- Is the optional render-markdown dependency loadable?
---
--- `tests/minimal_init.lua` normally puts it on 'runtimepath', but a bare
--- `PlenaryBustedFile` re-runs the file in a child that only gets plenary on
--- 'runtimepath' (no `-u minimal_init`), so fall back to the same checkout
--- resolution minimal_init uses. Absent checkout => the engine specs go pending.
---@return boolean
local function have_engine()
    if pcall(require, "render-markdown") then
        return true
    end
    local path = vim.env.RENDER_MARKDOWN_PATH or vim.fn.expand("~/.local/share/nvim/lazy/render-markdown.nvim")
    if vim.uv.fs_stat(path) then
        vim.opt.runtimepath:prepend(path)
        return (pcall(require, "render-markdown"))
    end
    return false
end

-- plenary's `pending()` only *declares* a pending entry (it prints and
-- returns), so the skip has to happen when the spec is declared, not from
-- before_each.
local ENGINE_PRESENT = have_engine()

--- Declare a real spec, or a pending placeholder when the engine is missing.
---@param desc string
---@param fn fun()
local function it_or_pending(desc, fn)
    if ENGINE_PRESENT then
        it(desc, fn)
    else
        pending(desc)
    end
end

--- Find the window currently showing `buf`.
---@param buf integer
---@return integer?
local function win_for_buf(buf)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(win) == buf then
            return win
        end
    end
    return nil
end

--- The live treesitter highlighter on `buf`.
---@param buf integer
---@return table hl
local function highlighter(buf)
    local hl = require("vim.treesitter.highlighter").active[buf]
    assert.is_not_nil(hl, "no treesitter highlighter on the buffer")
    return hl
end

--- Does `buf`'s live highlighter still run the per-row `conceal_lines` pass?
---
--- Reads `vim.treesitter.Query.has_conceal_line`, a documented Query field, off
--- the query the highlighter is using. This is the contract assertion: it is
--- the flag Neovim itself keys the pass on, expressed in public API.
---@param buf integer
---@return boolean armed
local function pass_armed(buf)
    local hl = highlighter(buf)
    local ts_query = hl:get_query("markdown")
    assert.is_not_nil(ts_query, "highlighter has no markdown query")
    return ts_query:query().has_conceal_line == true
end

--- Render-markdown's own extmarks currently in `buf` (i.e. its folding chrome).
---@param buf integer
---@return integer count
local function rm_mark_count(buf)
    local ts_ns = vim.api.nvim_create_namespace("nvim.treesitter.highlighter")
    local n = 0
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, {})) do
        if m[1] ~= ts_ns then
            n = n + 1
        end
    end
    return n
end

--- Open a chat in `mode`, assert the history buffer/window are the expected
--- ones, and return the chat.
---@param mode pi.LayoutMode
---@return pi.Chat chat
local function open_chat(mode)
    local chat = Chat.new(TAB, mode, {
        send = function()
            return true
        end,
    })
    chat:show()
    assert.is_true(chat:is_visible())
    local hbuf = chat._history:buf()
    -- Guard the assertions below against silently targeting the wrong buffer.
    assert.equals("pi-chat-history", vim.bo[hbuf].filetype)
    assert.equals("nofile", vim.bo[hbuf].buftype)
    assert.is_not_nil(win_for_buf(hbuf))
    return chat
end

--- Close the chat's windows/buffers hermetically (see render_contract_spec).
---@param chat pi.Chat?
local function teardown_chat(chat)
    if not chat then
        return
    end
    pcall(function()
        chat._layout:hide()
    end)
    pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
    local wins = vim.api.nvim_list_wins()
    for i = 2, #wins do
        pcall(vim.api.nvim_win_close, wins[i], false)
    end
end

--- Append one line through nvim's normal edit path.
---
--- Runs synchronously and inside the caller's 'modifiable' window, so the
--- `on_bytes` hook (if any) has already fired when this returns: no
--- `vim.wait`, which would hide a missing hook.
---@param buf integer
local function append_line(buf)
    local last = vim.api.nvim_buf_line_count(buf)
    vim.api.nvim_buf_set_lines(buf, last, last, false, { "x" })
end

--- A floating window over a markdown scratch buffer with a fenced code block,
--- `conceallevel = 2`, and a markdown highlighter running.
---@return integer buf
---@return integer win
local function fenced_scratch()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "markdown"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
        "# Concealed",
        "",
        "```lua",
        "print(1)",
        "```",
        "",
        "tail",
    })
    local win = vim.api.nvim_open_win(buf, false, {
        relative = "editor",
        row = 0,
        col = 0,
        width = 40,
        height = 10,
        style = "minimal",
    })
    vim.wo[win].conceallevel = 2
    vim.treesitter.start(buf, "markdown")
    return buf, win
end

--- Buffer rows holding a `fenced_code_block_delimiter` (the ``` fences).
---@param buf integer
---@return integer[] rows
local function delimiter_rows(buf)
    local trees = vim.treesitter.get_parser(buf, "markdown"):parse()
    assert.is_not_nil(trees[1], "no treesitter tree for the fixture")
    local rows = {}
    ---@param node userdata
    local function walk(node)
        if node:type() == "fenced_code_block_delimiter" then
            rows[#rows + 1] = node:range()
        end
        for child in node:iter_children() do
            walk(child)
        end
    end
    walk(trees[1]:root())
    return rows
end

describe("conceal_lines: pi owns the history highlighter", function()
    local chat
    local saved_env_lazy
    local real_worktree_module

    before_each(function()
        chat = nil
        if not ENGINE_PRESENT then
            return
        end
        -- The plugin probes lazy.nvim (when it is loaded at all) to find its
        -- lazy-loaded file_types/change_events. A partially initialised lazy
        -- inherited from a user config makes that probe throw, and it is
        -- irrelevant to this contract: stub it so the spec is hermetic.
        local env = require("render-markdown.lib.env")
        saved_env_lazy = env.lazy
        env.lazy = function()
            return {}
        end
        local rm = require("render-markdown")
        rm.setup({ file_types = { "markdown" } })
        -- pi.setup() normally does this (lua/pi/init.lua), and render-markdown
        -- parses the buffer through vim.treesitter.get_parser(buf), which needs
        -- a parser for the buffer's filetype.
        vim.treesitter.language.register("markdown", "pi-chat-history")
        -- What plugin/render-markdown.lua does (it never runs here: the child is
        -- started with --noplugin). `manager.init()` is the load-bearing part
        -- (G8); `log.init()` is required because the render path logs.
        require("render-markdown.core.log").init()
        require("render-markdown.core.manager").init()
        -- `pi.worktree` is stubbed through package.loaded so `Chat:show()` does
        -- not shell out to `git` (this checkout is a linked worktree).
        real_worktree_module = package.loaded["pi.worktree"]
        package.loaded["pi.worktree"] = {
            detect = function()
                return nil
            end,
        }
        Config.setup({ render = { engine = "render-markdown" } })
    end)

    after_each(function()
        if ENGINE_PRESENT then
            pcall(vim.api.nvim_del_augroup_by_name, "RenderMarkdown")
            pcall(vim.api.nvim_del_user_command, "RenderMarkdown")
            -- Deleting the augroup invalidates the manager's cached group id,
            -- so drop the module too: the next before_each re-creates both.
            package.loaded["render-markdown.core.manager"] = nil
            local env = require("render-markdown.lib.env")
            if saved_env_lazy then
                env.lazy = saved_env_lazy
            end
            package.loaded["pi.worktree"] = real_worktree_module
        end
        Render._reset()
        Config.setup({})
        teardown_chat(chat)
        chat = nil
    end)

    it_or_pending("reports applied and ends the pass, without touching internals", function()
        chat = open_chat("side")
        local hbuf = chat._history:buf()
        -- pi never starts a highlighter for the history buffer (the builtin
        -- engine renders without one), so start the one a `FileType` hook
        -- would: a plain `vim.treesitter.start` on markdown, which is armed.
        vim.treesitter.start(hbuf, "markdown")

        -- Baseline: the stock highlighter does run the pass. This is what makes
        -- the assertion below meaningful instead of vacuous.
        assert.is_true(pass_armed(hbuf), "a plain vim.treesitter.start('markdown') must arm the pass")

        assert.equals("applied", Render.disable_conceal_line_rehighlight(hbuf))
        assert.is_false(pass_armed(hbuf), "the owned highlighter's query must carry no conceal_lines")
    end)

    it_or_pending("keeps render-markdown's rendering and geometry intact", function()
        chat = open_chat("side")
        local hbuf = chat._history:buf()
        vim.treesitter.start(hbuf, "markdown")
        local hwin = assert(win_for_buf(hbuf), "history buffer has no window")
        vim.wo[hwin].conceallevel = 2

        -- Let render-markdown draw its chrome on the armed highlighter first.
        require("render-markdown").render({ buf = hbuf, force = true })
        vim.wait(500, function()
            return rm_mark_count(hbuf) > 0
        end)
        local marks_before = rm_mark_count(hbuf)
        local height_before = vim.api.nvim_win_text_height(hwin, {}).all
        assert.is_true(marks_before > 0, "render-markdown must have rendered the fixture")

        assert.equals("applied", Render.disable_conceal_line_rehighlight(hbuf))
        require("render-markdown").render({ buf = hbuf, force = true })
        vim.wait(500, function()
            return rm_mark_count(hbuf) > 0
        end)

        -- The takeover must not cost a single visible thing: same chrome, same
        -- wrapped height. The folding comes from render-markdown's marks, not
        -- from the pass pi removed.
        assert.equals(marks_before, rm_mark_count(hbuf), "render-markdown's marks must survive the takeover")
        assert.equals(height_before, vim.api.nvim_win_text_height(hwin, {}).all)
    end)

    it_or_pending("a later buffer change cannot bring an armed highlighter back", function()
        chat = open_chat("side")
        local hbuf = chat._history:buf()
        vim.treesitter.start(hbuf, "markdown")
        assert.equals("applied", Render.disable_conceal_line_rehighlight(hbuf))
        assert.is_false(pass_armed(hbuf))

        -- A third party's FileType hook (or a restart) re-arms a fresh
        -- highlighter; the on_bytes hook installed by `attach_history` must
        -- take it back inside the edit below, synchronously — hence the
        -- assertion immediately after, with no vim.wait.
        vim.treesitter.stop(hbuf)
        vim.treesitter.start(hbuf, "markdown")
        assert.is_true(pass_armed(hbuf), "the restarted highlighter must be armed for this spec to mean anything")

        chat._history:_with_modifiable(function()
            append_line(hbuf)
        end)
        assert.is_false(pass_armed(hbuf), "the buffer change must leave an unarmed highlighter behind")
    end)
end)

describe("concealed geometry", function()
    local buf
    local win

    before_each(function()
        -- Engine-independent: the helper only reads the treesitter highlighter.
        Config.setup({ render = { engine = "builtin" } })
        buf, win = fenced_scratch()
    end)

    after_each(function()
        pcall(vim.treesitter.stop, buf)
        pcall(vim.api.nvim_win_close, win, true)
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        Config.setup({})
    end)

    it("keeps fenced delimiters collapsed (geometry unchanged)", function()
        local rows = delimiter_rows(buf)
        assert.equals(2, #rows, "the fixture must have an opening and a closing fence")

        -- nvim installs these marks during redraw; a headless editor draws no
        -- window, so install the same `conceal_lines` extmark nvim would.
        local ns = vim.api.nvim_create_namespace("pi-render-conceal-lines-test")
        for _, row in ipairs(rows) do
            vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { end_line = row, conceal_lines = "" })
        end

        local function row_height(row)
            return vim.api.nvim_win_text_height(win, { start_row = row, end_row = row }).all
        end
        local function buffer_height()
            return vim.api.nvim_win_text_height(win, {}).all
        end

        for _, row in ipairs(rows) do
            assert.equals(0, row_height(row), "fence row " .. row .. " must render collapsed")
        end
        local collapsed = buffer_height()
        assert.is_true(pass_armed(buf), "the stock markdown query must be armed here")

        assert.equals("applied", Render.disable_conceal_line_rehighlight(buf))
        assert.is_false(pass_armed(buf))

        -- The user-visible folding is untouched: same rows, same total height.
        for _, row in ipairs(rows) do
            assert.equals(0, row_height(row), "fence row " .. row .. " must stay collapsed")
        end
        assert.equals(collapsed, buffer_height())
    end)
end)

describe("builtin engine", function()
    local saved_worktree_module

    before_each(function()
        Config.setup({ render = { engine = "builtin" } })
        saved_worktree_module = package.loaded["pi.worktree"]
        package.loaded["pi.worktree"] = {
            detect = function()
                return nil
            end,
        }
    end)

    after_each(function()
        package.loaded["pi.worktree"] = saved_worktree_module
        Render._reset()
        Config.setup({})
    end)

    it("leaves the highlighter alone", function()
        local buf = vim.api.nvim_create_buf(false, true)
        vim.bo[buf].filetype = "markdown"
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Title", "", "prose", "", "tail" })
        vim.treesitter.start(buf, "markdown")

        -- `attach_history` returns early for the builtin engine: no on_bytes
        -- hook, no takeover, and never an error.
        assert.has_no.errors(function()
            Render.attach_history(buf)
        end)

        vim.bo[buf].modifiable = true
        append_line(buf)
        vim.bo[buf].modifiable = false
        assert.is_true(pass_armed(buf), "builtin engine must not install a takeover hook")

        vim.api.nvim_buf_delete(buf, { force = true })
    end)
end)

describe("safe no-ops", function()
    local created

    before_each(function()
        Config.setup({ render = { engine = "builtin" } })
        created = {}
    end)

    after_each(function()
        for _, buf in ipairs(created) do
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
        created = {}
        Config.setup({})
    end)

    it("reports no-highlighter for a buffer without a treesitter highlighter", function()
        local buf = vim.api.nvim_create_buf(false, true)
        created[#created + 1] = buf
        assert.equals("no-highlighter", Render.disable_conceal_line_rehighlight(buf))
    end)

    it("never starts a highlighter on a buffer that has none", function()
        local buf = vim.api.nvim_create_buf(false, true)
        created[#created + 1] = buf
        -- No filetype on purpose: nvim's own `ftplugin/markdown.lua` starts
        -- treesitter on FileType, which would give the buffer a highlighter
        -- before pi is asked (verified: without it, `active[buf]` is nil).
        assert.is_nil(require("vim.treesitter.highlighter").active[buf])
        assert.is_false(Render.own_history_highlighter(buf))
        -- Starting one would be a behaviour change (and would cost the very
        -- pass this module exists to avoid): the buffer must stay unhighlighted.
        assert.is_nil(require("vim.treesitter.highlighter").active[buf])
    end)

    it("reports no-highlighter for a deleted buffer and never throws", function()
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_delete(buf, { force = true })
        local ok, got = pcall(Render.disable_conceal_line_rehighlight, buf)
        assert(ok, tostring(got))
        assert.equals("no-highlighter", got)
    end)

    it("is idempotent: re-running keeps the same highlighter", function()
        local buf = vim.api.nvim_create_buf(false, true)
        created[#created + 1] = buf
        vim.bo[buf].filetype = "markdown"
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# Title", "", "tail" })
        vim.treesitter.start(buf, "markdown")

        assert.is_true(Render.own_history_highlighter(buf))
        local first = highlighter(buf)
        -- A second call must be a no-op identity check, not a restart: stopping
        -- and recreating a highlighter per flush would be its own perf bug.
        assert.is_true(Render.own_history_highlighter(buf))
        assert.equals(first, highlighter(buf))
        assert.is_false(pass_armed(buf))

        pcall(vim.treesitter.stop, buf)
    end)
end)
