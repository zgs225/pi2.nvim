-- Agent-owns-the-tab layout: `layout.side.full_tab = "always"` is the shipped
-- default, so `pi.show()` in a tab that already shows several windows opens its
-- own tab instead of falling back to the split, and split mode honours
-- `layout.side.width` — the chat column used to be squeezed to a side panel's
-- width because the panels carved their columns out of the chat column.

local Chat = require("pi.ui.chat")
local Config = require("pi.config")
local Pi = require("pi")
local Rpc = require("pi.rpc")
local Sessions = require("pi.sessions.manager")
local Sidebar = require("pi.ui.sidebar")
local Workspace = require("pi.ui.workspace")

local MIN_CHAT_WIDTH = 40

Config.setup({})
Pi.setup({})

--- A full side-layout table (a table value is used verbatim, so a partial one
--- would drop `panels`).
---@param width number chat column width spec
---@param full_tab "auto"|"always"|"never"
---@return pi.SideLayout
local function side_cfg(width, full_tab)
    return {
        position = "left",
        width = width,
        full_tab = full_tab,
        panels = {
            history = { winbar = true },
            prompt = { winbar = true },
            attachments = { winbar = true },
        },
    }
end

---@return pi.TabId
local function current_tab()
    return vim.api.nvim_get_current_tabpage()
end

---@param tab pi.TabId
---@return integer[]
local function frame_wins(tab)
    local out = {}
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_get_config(win).relative == "" then
            out[#out + 1] = win
        end
    end
    return out
end

---@return integer
local function scratch_buf()
    return vim.api.nvim_create_buf(false, true)
end

--- Leave the tab with exactly one ordinary empty window (what `:tabnew`
--- leaves), so a leaked chat window cannot turn the next takeover into a split.
local function reset_tab_window()
    pcall(vim.cmd, "silent! only")
    local win = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_win_get_buf(win)
    local reusable = vim.bo[buf].buftype == "" and vim.api.nvim_buf_get_name(buf) == "" and not vim.bo[buf].modified
    if not reusable then
        vim.api.nvim_set_option_value("winfixbuf", false, { win = win })
        pcall(vim.api.nvim_win_set_buf, win, vim.api.nvim_create_buf(true, false))
    end
end

---@return string path of a temp file holding a few lines
local function temp_file()
    local path = vim.fn.tempname() .. ".lua"
    vim.fn.writefile({ "local M = {}", "return M" }, path)
    return path
end

--- Open a side-layout chat in the current tab (no RPC: `Chat.new` is given a
--- send stub, exactly as the other layout specs do).
---@return pi.Chat
local function open_chat()
    local chat = Chat.new(current_tab(), "side", {
        send = function()
            return true
        end,
    })
    chat:ensure_shown_and_focus_prompt()
    return chat
end

---@param chat pi.Chat
local function close_chat(chat)
    pcall(function()
        chat._layout:hide()
    end)
    pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
end

--- Open the sessions column on the left and the todo + tasks column on the
--- right, the three panels the shipped defaults auto-open with the chat.
---@param tab pi.TabId
local function claim_panels(tab)
    assert(Workspace.claim_panel(tab, "sessions", scratch_buf(), { edge = "left", width = 0.2 }))
    assert(Workspace.claim_panel(tab, "todo", scratch_buf(), { edge = "right", width = 0.2 }))
    assert(Workspace.claim_panel(tab, "tasks", scratch_buf(), { edge = "right", width = 0.2 }))
    Workspace.flush()
end

describe("agent-owns-the-tab split geometry", function()
    local saved_columns
    local saved_lines

    before_each(function()
        saved_columns = vim.o.columns
        saved_lines = vim.o.lines
        Config.setup({})
        Workspace._reset()
        Sidebar._reset()
        reset_tab_window()
        -- The panels are claimed explicitly by `claim_panels`; the shipped
        -- auto-open would stack a second set of windows on the same columns.
        Config.options.sessions_list.auto_open = false
        Config.options.todo.panel.open_with_chat = false
        Config.options.tasks_panel.open_with_chat = false
        vim.o.columns = 190
        vim.o.lines = 50
    end)

    after_each(function()
        vim.o.columns = saved_columns
        vim.o.lines = saved_lines
        Workspace._reset()
        Sidebar._reset()
        pcall(vim.cmd, "silent! only")
        Config.setup({})
    end)

    it("keeps the configured chat width with both side panels open", function()
        Config.options.layout.side = side_cfg(0.55, "never")
        vim.cmd("edit " .. vim.fn.fnameescape(temp_file()))
        local code_win = vim.api.nvim_get_current_win()
        local chat = open_chat()
        local tab = current_tab()
        claim_panels(tab)

        local chat_win = assert(chat._layout:history_win())
        local chat_width = vim.api.nvim_win_get_width(chat_win)
        -- 55% of 190, the two 20% columns and their separators leave 7 columns
        -- for the code view — the chat column cannot take their space.
        assert.are.equal(math.floor(190 * 0.55), chat_width)
        assert.is_true(chat_width >= MIN_CHAT_WIDTH)
        assert.is_true(chat_width <= 190 - 38 - 38 - 2)
        assert.is_true(vim.api.nvim_win_get_width(code_win) >= 1, "the code view keeps at least one column")

        -- Every frame window is inside the editor, and each column plus its
        -- separator adds up to the editor width exactly.
        local columns = {}
        for _, win in ipairs(frame_wins(tab)) do
            local col = vim.fn.win_screenpos(win)[2]
            local width = vim.api.nvim_win_get_width(win)
            assert.is_true(col >= 1)
            assert.is_true(col + width - 1 <= 190, "window " .. win .. " runs past the editor")
            columns[col] = math.max(columns[col] or 0, width)
        end
        local total, ncols = 0, 0
        for _, width in pairs(columns) do
            total = total + width
            ncols = ncols + 1
        end
        assert.are.equal(190, total + ncols - 1, "columns + separators fill the tab")

        close_chat(chat)
    end)

    it("makes layout.side.width change the chat column (0.40 vs 0.60)", function()
        --- Open a chat in its own tab and return the chat column width.
        ---@param ratio number
        ---@return integer
        local function width_at(ratio)
            vim.cmd("tabnew")
            Config.options.layout.side = side_cfg(ratio, "never")
            vim.cmd("edit " .. vim.fn.fnameescape(temp_file()))
            local chat = open_chat()
            claim_panels(current_tab())
            local history = chat._layout:history_win()
            assert.is_not_nil(history)
            local width = vim.api.nvim_win_get_width(history)
            close_chat(chat)
            vim.cmd("tabclose")
            return width
        end

        local narrow = width_at(0.40)
        local wide = width_at(0.60)

        assert.are.equal(math.floor(190 * 0.40), narrow)
        -- 60% of 190 is 114, but the panels and separators leave 112 for the
        -- chat + code view; the code view keeps its last column.
        assert.are.equal(111, wide)
        assert.is_true(wide > narrow, "a bigger ratio must produce a wider chat column")
    end)
end)

describe("pi.show on a multi-window tab", function()
    local real_rpc = { start = Rpc.start, stop = Rpc.stop, send = Rpc.send }

    ---@type table<string, fun(cmd: table): table>
    local responders = {}

    local function install_stub()
        responders = {}
        Rpc.start = function(self)
            self._job_id = 999
            return true
        end
        Rpc.stop = function(self)
            self._job_id = nil
            self._pending = {}
        end
        Rpc.send = function(self, cmd, callback)
            if not self._job_id then
                return false
            end
            if not cmd.id then
                cmd.id = self._tab .. ":" .. self._req_id
                self._req_id = self._req_id + 1
            end
            local responder = responders[cmd.type]
            if callback and responder then
                local res = responder(cmd)
                vim.schedule(function()
                    callback(res)
                end)
            end
            return true
        end
        responders.get_commands = function()
            return { type = "response", success = true, data = { commands = {} } }
        end
        responders.get_state = function()
            return {
                type = "response",
                success = true,
                data = { model = { provider = "qwen", id = "qwen3-max" }, thinkingLevel = "off" },
            }
        end
    end

    local function restore_stub()
        for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
            if vim.api.nvim_get_current_tabpage() ~= tab then
                vim.api.nvim_set_current_tabpage(tab)
            end
            Sessions.stop()
        end
        while #vim.api.nvim_list_tabpages() > 1 do
            vim.cmd("tabclose")
        end
        Rpc.start = real_rpc.start
        Rpc.stop = real_rpc.stop
        Rpc.send = real_rpc.send
    end

    before_each(function()
        Workspace._reset()
        Sidebar._reset()
        install_stub()
        reset_tab_window()
    end)

    after_each(function()
        restore_stub()
        reset_tab_window()
        Workspace._reset()
        Sidebar._reset()
        Config.setup({})
    end)

    it("always: opens its own tab instead of splitting a two-window tab", function()
        assert.are.equal("always", Config.resolve_side_layout().full_tab, "the shipped default")
        local original_tab = current_tab()
        vim.cmd("edit " .. vim.fn.fnameescape(temp_file()))
        vim.cmd("vsplit")
        vim.cmd("edit " .. vim.fn.fnameescape(temp_file()))
        local original_wins = frame_wins(original_tab)
        local original_bufs = {}
        for _, win in ipairs(original_wins) do
            original_bufs[win] = vim.api.nvim_win_get_buf(win)
        end
        local tabs = #vim.api.nvim_list_tabpages()

        Pi.show({ layout = "side" })

        assert.are.equal(tabs + 1, #vim.api.nvim_list_tabpages(), "a new tabpage was created")
        local agent_tab = current_tab()
        assert.are.not_equal(original_tab, agent_tab)
        local session = assert(Sessions.get())
        assert.are.equal(agent_tab, session.tab)
        assert.are.equal("full", Workspace.mode(agent_tab), "the agent owns its own tab")

        -- The original tab is untouched: same windows, same buffers, no agent.
        assert.are.same(original_wins, frame_wins(original_tab))
        for win, buf in pairs(original_bufs) do
            assert.are.equal(buf, vim.api.nvim_win_get_buf(win))
        end
        vim.api.nvim_set_current_tabpage(original_tab)
        assert.is_nil(Sessions.get(), "the agent did not bind a session to the old tab")
    end)

    it("auto: still takes over a single unnamed, unmodified window", function()
        Config.options.layout.side = side_cfg(0.55, "auto")
        local tab = current_tab()
        local tabs = #vim.api.nvim_list_tabpages()

        Pi.show({ layout = "side" })

        assert.are.equal(tabs, #vim.api.nvim_list_tabpages(), "no new tab for a takeover")
        assert.are.equal("full", Workspace.mode(tab))
        assert.are.equal(tab, assert(Sessions.get()).tab)
    end)

    it("auto: still falls back to the split for a single named window", function()
        Config.options.layout.side = side_cfg(0.55, "auto")
        local tab = current_tab()
        vim.cmd("edit " .. vim.fn.fnameescape(temp_file()))
        local tabs = #vim.api.nvim_list_tabpages()

        Pi.show({ layout = "side" })

        assert.are.equal(tabs, #vim.api.nvim_list_tabpages(), "a named file keeps the split")
        assert.are.equal("split", Workspace.mode(tab))
        assert.are.equal(tab, assert(Sessions.get()).tab)
    end)
end)
