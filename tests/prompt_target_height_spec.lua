-- The geometry pass and the typing path must agree on how tall the prompt is
-- (issue #135).
--
-- `Workspace.apply_chat_heights` allocated the prompt the number of LOGICAL
-- buffer lines (+1 status row), while `Prompt:resize()` sizes it by its VISUAL
-- (wrapped) lines. A long wrapped input line was therefore cut by every wrap
-- row it needed after each geometry pass, and the next keystroke grew the
-- prompt again, taking those rows out of the history.
--
-- Measured on Neovim v0.12.6 at lines=24 columns=80 with a 200-column line in a
-- 46-column prompt: 5 buffer lines occupy 9 visual rows, so the prompt needs 11
-- rows (9 + status + winbar), `content_height()` returned 7 and
-- `Workspace.apply` gave it 7 rows while the history grew by the difference.
local Chat = require("pi.ui.chat")
local Sidebar = require("pi.ui.sidebar")
local Workspace = require("pi.ui.workspace")

local TAB = 874
local LONG = string.rep("x", 200)

---@return pi.Chat
local function setup_chat()
    local chat = Chat.new(TAB, "side", {
        send = function()
            return true
        end,
    })
    chat:ensure_shown_and_focus_prompt()
    return chat
end

local function teardown_chat(chat)
    chat._layout:hide()
    pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
    local wins = vim.api.nvim_list_wins()
    for i = 2, #wins do
        pcall(vim.api.nvim_win_close, wins[i], false)
    end
end

describe("prompt height: geometry pass vs typing (#135)", function()
    local chat, prompt, pwin, hwin
    local saved

    before_each(function()
        saved = {
            lines = vim.o.lines,
            columns = vim.o.columns,
            cmdheight = vim.o.cmdheight,
            laststatus = vim.o.laststatus,
            showtabline = vim.o.showtabline,
        }
        -- 'laststatus' is pinned to 2 on purpose: the column budget is exact
        -- there in both trees, so this spec does not depend on issue #134.
        vim.o.lines = 24
        vim.o.columns = 80
        vim.o.cmdheight = 0
        vim.o.laststatus = 2
        vim.o.showtabline = 0
        Workspace._reset()
        Sidebar._reset()
        chat = setup_chat()
        prompt = chat._prompt
        pwin = assert(chat._layout:prompt_win())
        hwin = assert(chat._layout:history_win())
        -- A line long enough to wrap several times in the prompt column.
        vim.api.nvim_buf_set_lines(prompt:buf(), 0, -1, false, { LONG, "line", "line", "line", "line" })
        -- Let the content path settle the way two keystrokes would: the first
        -- pass runs against the status-line extmark the wholesale buffer change
        -- invalidated, the second one sees the fresh one.
        for _ = 1, 2 do
            prompt:resize()
            prompt:_render_statusline()
        end
    end)

    after_each(function()
        teardown_chat(chat)
        vim.o.lines = saved.lines
        vim.o.columns = saved.columns
        vim.o.cmdheight = saved.cmdheight
        vim.o.laststatus = saved.laststatus
        vim.o.showtabline = saved.showtabline
    end)

    it("the height it settles on is the wrapped (visual) one", function()
        local natural = vim.api.nvim_win_get_height(pwin)
        assert.is_true(
            natural > vim.api.nvim_buf_line_count(prompt:buf()) + 1,
            "the wrapped line must make the prompt taller than its logical line count"
        )
        assert.are.equal(natural, prompt:content_height())
    end)

    it("a geometry pass does not shrink the prompt below its wrapped content", function()
        local natural = vim.api.nvim_win_get_height(pwin)
        Workspace.apply(vim.api.nvim_get_current_tabpage())
        assert.are.equal(natural, vim.api.nvim_win_get_height(pwin))
        assert.are.equal(
            Sidebar.height_budget(2),
            vim.api.nvim_win_get_height(pwin) + vim.api.nvim_win_get_height(hwin),
            "prompt + history still fill the column budget"
        )
    end)

    it("typing right after a geometry pass does not resize the prompt", function()
        local natural = vim.api.nvim_win_get_height(pwin)
        Workspace.apply(vim.api.nvim_get_current_tabpage())
        prompt:resize()
        prompt:_render_statusline()
        assert.are.equal(natural, vim.api.nvim_win_get_height(pwin))
    end)
end)
