-- The deferred `startinsert` in `Prompt:focus` / `Prompt:focus_end` must not
-- fire once a dialog took the keyboard.
--
-- Reproduced in a real GUI before the fix: entering a session blocked on the
-- `ask` tool from `:PiSessions` (`<CR>`) left the editor in INSERT mode over the
-- `pi-ask` float — the float's buffer is read-only and binds normal-mode keys
-- only, so every keystroke was an E21. Cause: `startinsert` is editor-global,
-- and the prompt's scheduled copy ran one loop turn after the float had taken
-- focus. The guard is "am I still the current window?", and this spec pins both
-- halves of it: the dialog case does nothing, the ordinary case still enters
-- insert.
--
-- Mode itself cannot be observed in `--headless` (a headless editor never
-- really enters insert), so the assertions are on the `vim.cmd` calls the
-- deferred callback makes — the decisions, not the pixels.

local Config = require("pi.config")
local Prompt = require("pi.ui.chat.prompt")
local Attachments = require("pi.ui.chat.attachments")

local TAB = 90210

--- Run every callback already queued behind a `vim.schedule`.
local function drain()
    local done = false
    vim.schedule(function()
        done = true
    end)
    assert.is_true(vim.wait(5000, function()
        return done
    end, 5))
end

---@param calls string[]
---@param pattern string
---@return boolean
local function called(calls, pattern)
    for _, cmd in ipairs(calls) do
        if type(cmd) == "string" and cmd:match(pattern) then
            return true
        end
    end
    return false
end

describe("prompt focus deferral", function()
    local prompt ---@type pi.ChatPrompt
    local attachments ---@type pi.ChatAttachments
    local prompt_win ---@type integer
    local other_win ---@type integer
    local calls ---@type string[]
    local orig_cmd

    before_each(function()
        Config.setup({})
        attachments = Attachments.new()
        prompt = Prompt.new(TAB, attachments)

        vim.cmd("tabnew")
        -- The prompt needs a real window to be the "current" one.
        prompt_win = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(prompt_win, prompt:buf())
        -- `Prompt:focus` works on the window the layout handed the prompt
        -- (`_win`), which `Prompt:show()` normally sets.
        prompt._win = prompt_win
        -- Stand-in for a dialog window (the ask float is one of these).
        vim.cmd("vsplit")
        other_win = vim.api.nvim_get_current_win()

        calls = {}
        orig_cmd = vim.cmd
        vim.cmd = function(cmd)
            calls[#calls + 1] = cmd
            return orig_cmd(cmd)
        end
    end)

    after_each(function()
        vim.cmd = orig_cmd
        pcall(orig_cmd, "tabclose!")
        pcall(vim.api.nvim_buf_delete, prompt:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, attachments:buf(), { force = true })
        Config.setup({})
    end)

    it("enters insert when the prompt still holds the keyboard", function()
        prompt:focus()
        drain()
        assert.is_true(called(calls, "^startinsert"))
        assert.are.equal(prompt_win, vim.api.nvim_get_current_win())
    end)

    it("does nothing when a dialog took focus in the same loop turn", function()
        prompt:focus()
        -- The dialog opens before the deferred callback runs: exactly the
        -- `:PiSessions` <CR> → ask float ordering.
        vim.api.nvim_set_current_win(other_win)
        drain()

        assert.is_false(called(calls, "^startinsert"))
        assert.are.equal(other_win, vim.api.nvim_get_current_win())
    end)

    it("focus_end neither enters insert nor moves the cursor when focus moved", function()
        vim.api.nvim_buf_set_lines(prompt:buf(), 0, -1, false, { "first line", "second line" })
        vim.api.nvim_win_set_cursor(prompt_win, { 1, 0 })

        prompt:focus_end()
        vim.api.nvim_set_current_win(other_win)
        drain()

        assert.is_false(called(calls, "^startinsert"))
        assert.are.equal(other_win, vim.api.nvim_get_current_win())
        assert.are.same({ 1, 0 }, vim.api.nvim_win_get_cursor(prompt_win))
    end)

    it("focus_end still appends at the end of the draft when the prompt kept focus", function()
        vim.api.nvim_buf_set_lines(prompt:buf(), 0, -1, false, { "first line", "second line" })

        prompt:focus_end()
        drain()

        assert.is_true(called(calls, "^startinsert!"))
        assert.are.same({ 2, #"second line" }, vim.api.nvim_win_get_cursor(prompt_win))
    end)

    it("does not take the keyboard from an open ask float", function()
        -- A queued ask for a tab opens the moment that tab comes back on screen
        -- (the `TabEnter` hook) — and the session switch that landed there
        -- focuses the prompt right after. The float must keep the keyboard:
        -- visible but unable to receive keys is the worst of both.
        local Ask = require("pi.ui.ask")
        assert.is_true(Ask.open({
            questions = {
                {
                    id = "q1",
                    header = "Q",
                    question = "Which?",
                    options = { { label = "a" }, { label = "b" } },
                },
            },
        }, { on_done = function() end }))
        local float_win = vim.api.nvim_get_current_win()
        assert.are.equal("pi-ask", vim.bo[vim.api.nvim_win_get_buf(float_win)].filetype)

        prompt:focus()
        -- Asserted before draining too: the float re-asserts focus on the next
        -- tick, so a drained check would pass even while the cursor had been
        -- pulled into the prompt for a moment.
        assert.are.equal(float_win, vim.api.nvim_get_current_win())
        drain()

        assert.are.equal(float_win, vim.api.nvim_get_current_win())
        assert.is_false(called(calls, "^startinsert"))
    end)
end)
