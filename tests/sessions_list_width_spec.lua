-- Regression: session-list rows must be laid out against the panel's REAL text
-- width.
--
-- `M.format_line` used to emit the whole row whatever the window could show, so
-- with `sessions_list.width` narrow (0.2 of a wide editor) a long title ran past
-- the panel and Neovim guillotined it at the edge with no ellipsis — the tail was
-- silently lost while the panel still had room on other rows. The row text now
-- follows `nvim_win_get_width` of the panel (minus a one-column pad), so exactly
-- the overflow becomes `…` and a title that fits is never touched.

local Config = require("pi.config")
local SessionList = require("pi.ui.sessions")
local Sidebar = require("pi.ui.sidebar")

local ELLIPSIS = "…"
local TITLE = "Add Lua greet docstring comment block"

--- A fake session with just enough surface for the list.
---@param name string
---@return pi.Session
local function fake_session(name)
    local tab = vim.api.nvim_get_current_tabpage()
    return {
        tab = tab,
        attached_tab = tab,
        id = "sess-width",
        conversation_epoch = 0,
        rpc = {
            is_running = function()
                return true
            end,
            stop = function() end,
            send = function(_, _, cb)
                cb({ success = true, data = { sessionName = name } })
                return true
            end,
        },
        chat = {
            is_streaming = function()
                return false
            end,
            is_compacting = function()
                return false
            end,
            layout = function()
                return "side"
            end,
            set_status = function() end,
        },
    }
end

describe("sessions list row width", function()
    local saved_columns
    local saved_lines

    before_each(function()
        saved_columns = vim.o.columns
        saved_lines = vim.o.lines
        vim.o.columns = 120
        vim.o.lines = 40
        SessionList._reset()
    end)

    after_each(function()
        pcall(SessionList.close)
        SessionList._reset()
        Sidebar._reset()
        vim.o.columns = saved_columns
        vim.o.lines = saved_lines
    end)

    --- Open the list with `width` columns of side panel and one session titled
    --- `name`; hand the rendered first row, the window width and the row's
    --- extmarks to `fn`.
    ---@param width integer
    ---@param name string
    ---@param fn fun(line: string, win_width: integer, buf: integer)
    local function with_list(width, name, fn)
        Config.setup({ sessions_list = { mode = "side", width = width, collapse_subsessions = false } })
        local session = fake_session(name)
        local real_manager = package.loaded["pi.sessions.manager"]
        package.loaded["pi.sessions.manager"] = {
            list = function()
                return { session }
            end,
            get = function()
                return nil
            end,
            get_by_id = function()
                return nil
            end,
        }
        local ok, err = pcall(function()
            SessionList.open()
            -- let the (synchronous) name fetch land in the cache, then render
            vim.wait(200, function()
                return false
            end)
            SessionList._render()
            local win = SessionList.win(vim.api.nvim_get_current_tabpage())
            assert.is_not_nil(win)
            local buf = vim.api.nvim_win_get_buf(win)
            local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
            fn(line, vim.api.nvim_win_get_width(win), buf)
            -- Close before the next case: a surviving window would be reused at
            -- its old width instead of the width the next case configures.
            pcall(SessionList.close)
        end)
        package.loaded["pi.sessions.manager"] = real_manager
        if not ok then
            error(err)
        end
    end

    it("cuts a long title with an ellipsis at the panel's width", function()
        with_list(20, TITLE, function(line, win_width)
            -- the panel really is narrower than the row it must show
            assert.is_true(vim.fn.strdisplaywidth("  ● " .. TITLE) > win_width - 1)
            -- the row stays inside the panel (one column of pad), and says so
            assert.is_true(vim.fn.strdisplaywidth(line) <= win_width - 1)
            assert.are.equal(win_width - 1, vim.fn.strdisplaywidth(line))
            assert.are.equal(ELLIPSIS, line:sub(-#ELLIPSIS))
            -- the leading glyphs are intact: only the tail is cut
            assert.are.equal("  ● ", line:sub(1, #"  ● "))
        end)
    end)

    it("keeps the whole title when the panel is wide enough", function()
        with_list(48, TITLE, function(line, win_width)
            assert.is_true(vim.fn.strdisplaywidth("  ● " .. TITLE) <= win_width - 1)
            assert.are.equal("  ● " .. TITLE, line)
            assert.are_not.equal(ELLIPSIS, line:sub(-#ELLIPSIS))
        end)
    end)

    it("keeps more of the title as the panel grows", function()
        local narrow
        with_list(20, TITLE, function(line)
            narrow = line
        end)
        local wide
        with_list(40, TITLE, function(line)
            wide = line
        end)
        assert.is_true(vim.fn.strdisplaywidth(wide) > vim.fn.strdisplaywidth(narrow))
    end)

    it("lays rows out against the current tab, not a narrower list in another tab", function()
        -- Regression: the budget was the *narrowest* window showing the buffer
        -- across every tab, so a narrow side panel left open in one tab
        -- truncated the rows of the wide `:PiSessions` float in another.
        local sessions = { fake_session(TITLE) }
        local real_manager = package.loaded["pi.sessions.manager"]
        package.loaded["pi.sessions.manager"] = {
            list = function()
                return sessions
            end,
            get = function()
                return nil
            end,
            get_by_id = function()
                return nil
            end,
        }
        local ok, err = pcall(function()
            Config.setup({ sessions_list = { mode = "side", width = 20, collapse_subsessions = false } })
            SessionList.open()
            vim.wait(200, function()
                return false
            end)
            SessionList._render()

            vim.cmd("tabnew")
            Config.setup({ sessions_list = { mode = "side", width = 60, collapse_subsessions = false } })
            SessionList.open()
            vim.wait(200, function()
                return false
            end)
            SessionList._render()

            local win = SessionList.win(vim.api.nvim_get_current_tabpage())
            assert.is_not_nil(win)
            local buf = vim.api.nvim_win_get_buf(win)
            local line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
            -- The 60-column tab has room for the whole title; the 20-column
            -- window in the other tab must not shrink this render.
            assert.is_true(vim.fn.strdisplaywidth(line) > 20 - 1)
            assert.are.equal("  ● " .. TITLE, line)
        end)
        pcall(SessionList.close)
        pcall(vim.cmd, "tabonly")
        package.loaded["pi.sessions.manager"] = real_manager
        if not ok then
            error(err)
        end
    end)

    it("never leaves a highlight range past the cut row", function()
        with_list(20, TITLE, function(line, _, buf)
            local ns = vim.api.nvim_create_namespace("pi-sessions-list")
            local marks = vim.api.nvim_buf_get_extmarks(buf, ns, { 0, 0 }, { 0, -1 }, { details = true })
            assert.is_true(#marks > 0)
            for _, mark in ipairs(marks) do
                assert.is_true(mark[4].end_col <= #line)
            end
        end)
    end)

    it("cuts a wide-character title on a character boundary", function()
        with_list(20, "添加 greet 函数的 Lua docstring 注释说明", function(line, win_width)
            assert.is_true(vim.fn.strdisplaywidth(line) <= win_width - 1)
            assert.are.equal(ELLIPSIS, line:sub(-#ELLIPSIS))
            -- A byte-level cut would split a 3-byte character and leave its
            -- leading bytes behind; `str2list` reports those as raw bytes
            -- (0x80…0xFF) instead of code points.
            local head = line:sub(1, #line - #ELLIPSIS)
            for _, codepoint in ipairs(vim.fn.str2list(head)) do
                assert.is_true(codepoint < 0x80 or codepoint > 0xFF, "the cut must not split a UTF-8 character")
            end
        end)
    end)

    it("leaves the row alone when no width is given (pure formatter)", function()
        local line = SessionList.format_line({ name = TITLE, status = "idle", attention = 0 }, 0)
        assert.are.equal("  ● " .. TITLE, line)
    end)
end)
