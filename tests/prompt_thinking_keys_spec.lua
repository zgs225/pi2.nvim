-- Prompt-local Tab keymap (`prompt.keys.cycle_thinking`, default `<Tab>`):
-- cycles the current model's thinking level from the prompt buffer in insert
-- and normal mode without touching the history buffer's block-toggle mapping.
--
-- The mapping must stay a plain non-expr callback installed before the prompt
-- is focused: blink.cmp captures pre-existing buffer-local insert mappings on
-- InsertEnter as its fallback when the completion menu is closed, while an
-- open menu still selects its item. The assertions read the buffer-local
-- mapping table (`nvim_buf_get_keymap`) and never need an RPC backend.

local Config = require("pi.config")
local Chat = require("pi.ui.chat")

local TAB = 1341

describe("prompt thinking-level key", function()
    local chat, orig_prompt_keys, orig_cycle

    --- Buffer-local mapping for `lhs` in `mode`, or nil.
    ---@param buf integer
    ---@param mode string
    ---@param lhs string
    ---@return table?
    local function buf_map(buf, mode, lhs)
        for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
            if map.lhs == lhs then
                return map
            end
        end
        return nil
    end

    before_each(function()
        orig_prompt_keys = vim.deepcopy(Config.options.prompt.keys)
        local pi_mod = require("pi")
        orig_cycle = pi_mod.cycle_thinking_level
        chat = Chat.new(TAB, "side", {
            send = function()
                return true
            end,
        })
    end)

    after_each(function()
        require("pi").cycle_thinking_level = orig_cycle
        Config.options.prompt.keys = orig_prompt_keys
        pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
    end)

    it("ships <Tab> as the default prompt cycle-thinking key", function()
        assert.are.equal("<Tab>", Config.options.prompt.keys.cycle_thinking)
    end)

    it("binds <Tab> buffer-locally on the prompt in insert and normal mode", function()
        chat:_set_keymaps()
        local pbuf = chat._prompt:buf()
        for _, mode in ipairs({ "i", "n" }) do
            local map = buf_map(pbuf, mode, "<Tab>")
            assert.is_not_nil(map, mode .. " <Tab> must be mapped on the prompt")
            assert.are.equal("π: cycle thinking level", map.desc)
            assert.are.equal("function", type(map.callback))
            -- Non-expr so blink.cmp can capture it as its InsertEnter fallback.
            assert.is_true(map.expr == 0 or map.expr == nil)
        end
    end)

    it("leaves history <Tab> as its own block toggle and adds no insert mapping there", function()
        chat:_set_keymaps()
        local hbuf = chat._history:buf()
        local normal = buf_map(hbuf, "n", "<Tab>")
        assert.is_not_nil(normal)
        assert.are.equal("Toggle block under cursor", normal.desc)
        assert.is_nil(buf_map(hbuf, "i", "<Tab>"))

        -- Nothing leaks onto buffers without the prompt-local binding.
        local other = vim.api.nvim_create_buf(false, true)
        assert.is_nil(buf_map(other, "i", "<Tab>"))
        assert.is_nil(buf_map(other, "n", "<Tab>"))
        pcall(vim.api.nvim_buf_delete, other, { force = true })
    end)

    it("routes the mapping callback to pi.cycle_thinking_level", function()
        chat:_set_keymaps()
        local pi_mod = require("pi")
        local calls = 0
        pi_mod.cycle_thinking_level = function()
            calls = calls + 1
        end
        local pbuf = chat._prompt:buf()
        for _, mode in ipairs({ "i", "n" }) do
            local map = buf_map(pbuf, mode, "<Tab>")
            assert.is_not_nil(map)
            map.callback()
        end
        assert.are.equal(2, calls)
    end)

    it("honours a configured cycle_thinking key and drops the default <Tab>", function()
        Config.options.prompt.keys = { cycle_thinking = "<F8>" }
        chat:_set_keymaps()
        local pbuf = chat._prompt:buf()
        for _, mode in ipairs({ "i", "n" }) do
            local map = buf_map(pbuf, mode, "<F8>")
            assert.is_not_nil(map, mode .. " <F8> must be mapped on the prompt")
            assert.are.equal("π: cycle thinking level", map.desc)
            assert.is_nil(buf_map(pbuf, mode, "<Tab>"), mode .. " <Tab> must stay unbound")
        end
    end)

    it("binds nothing when cycle_thinking is false", function()
        Config.options.prompt.keys = { cycle_thinking = false }
        chat:_set_keymaps()
        local pbuf = chat._prompt:buf()
        for _, mode in ipairs({ "i", "n" }) do
            assert.is_nil(buf_map(pbuf, mode, "<Tab>"))
        end
        -- Other prompt keymaps are still installed.
        assert.is_not_nil(buf_map(pbuf, "n", "<CR>"))
    end)

    it("falls back to <Tab> when prompt.keys or cycle_thinking is missing", function()
        Config.options.prompt.keys = {}
        chat:_set_keymaps()
        for _, mode in ipairs({ "i", "n" }) do
            assert.is_not_nil(buf_map(chat._prompt:buf(), mode, "<Tab>"))
        end
        chat._keymaps_set = false
        Config.options.prompt.keys = nil
        pcall(vim.api.nvim_buf_del_keymap, chat._prompt:buf(), "n", "<Tab>")
        pcall(vim.api.nvim_buf_del_keymap, chat._prompt:buf(), "i", "<Tab>")
        chat:_set_keymaps()
        for _, mode in ipairs({ "i", "n" }) do
            assert.is_not_nil(buf_map(chat._prompt:buf(), mode, "<Tab>"))
        end
    end)

    it("honours a KeySpec modes override", function()
        Config.options.prompt.keys = { cycle_thinking = { "<F9>", modes = { "n" } } }
        chat:_set_keymaps()
        local pbuf = chat._prompt:buf()
        local normal = buf_map(pbuf, "n", "<F9>")
        assert.is_not_nil(normal)
        assert.are.equal("π: cycle thinking level", normal.desc)
        assert.is_nil(buf_map(pbuf, "i", "<F9>"))
    end)
end)
