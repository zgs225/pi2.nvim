-- Headless e2e: `<Tab>` on the REAL prompt buffer cycles the current model's
-- thinking level in insert AND normal mode, while staying prompt-buffer-only.
--
-- The contract under test:
--   * the prompt buffer carries a buffer-local `<Tab>` mapping in both insert
--     and normal mode, desc `π: cycle thinking level`, callback function and
--     non-expr (non-expr matters for blink.cmp's InsertEnter fallback);
--   * the history buffer's normal `<Tab>` keeps its block-toggle mapping;
--   * pressing `<Tab>` (in one feedkeys sequence with the surrounding text, G5)
--     cycles once in insert mode without inserting a tab byte or raw keycode
--     garbage, and cycles in normal mode without editing the prompt;
--   * outside the prompt buffer `i<Tab>XY` still inserts a real tab character
--     and never triggers the thinking-level cycle.
--
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/prompt_tab_e2e.lua
--
-- Isolation (G17/G18), before `require("pi")`: the agent dir, the prompt-history
-- base dir and the draft path are redirected to temp paths, so the spawned
-- backend cannot write into ~/.pi/agent and no user history/draft is touched.
-- `_agent.send` is stubbed, so no model call happens and no transcript is
-- written. G18 is asserted: the real sessions dir is counted before and after,
-- and the temp agent dir must contain no `*.jsonl`.

local real_sessions_dir = vim.fn.expand("~/.pi/agent/sessions")
--- @param dir string
--- @return integer
local function count_jsonl(dir)
    return #vim.fn.globpath(dir, "**/*.jsonl", false, true)
end

local real_sessions_before = count_jsonl(real_sessions_dir)
local agent_dir = vim.fn.tempname()

vim.env.PI_CODING_AGENT_DIR = agent_dir
require("pi.prompt_history")._set_base_dir(vim.fn.tempname())
require("pi.draft")._set_path(vim.fn.tempname() .. "/draft.txt")

local failures = {}

--- Record one assertion. `detail` should carry the got/want evidence.
---@param name string assertion label
---@param ok boolean assertion result
---@param detail? string got/want evidence
local function check(name, ok, detail)
    print(string.format("[%s] %s%s", ok and "PASS" or "FAIL", name, detail and (" — " .. detail) or ""))
    if not ok then
        failures[#failures + 1] = name
    end
end

--- @param ft string
--- @return integer? buf first buffer carrying this filetype
local function find_buf(ft)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[b].filetype == ft then
            return b
        end
    end
end

--- @param buf integer
--- @return string[]
local function lines_of(buf)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

--- @param buf integer
--- @return string
local function text_of(buf)
    return table.concat(lines_of(buf), "\n")
end

--- Find a buffer-local mapping for `lhs` in `mode`.
--- @param buf integer
--- @param mode string
--- @param lhs string
--- @return table?
local function find_buf_map(buf, mode, lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
        if m.lhs == lhs then
            return m
        end
    end
end

--- Drain scheduled callbacks queued ahead of a marker, so pending WinEnter /
--- startinsert work has run before the next step.
---@return boolean drained
local function drain()
    local drained = false
    vim.schedule(function()
        drained = true
    end)
    return vim.wait(10000, function()
        return drained
    end, 20)
end

--- Feed ONE key sequence (real key bytes) and let Neovim process all of it.
---@param seq string raw key sequence
local function feed(seq)
    vim.api.nvim_feedkeys(seq, "x", false)
end

local pi_mod
local orig_cycle_thinking_level
local counter = { cycles = 0 }

local ok_body, err = pcall(function()
    pi_mod = require("pi")
    orig_cycle_thinking_level = pi_mod.cycle_thinking_level
    pi_mod.show({ layout = "side" })
    vim.wait(10000, function()
        return find_buf("pi-chat-prompt") ~= nil
    end, 20)

    local pbuf = find_buf("pi-chat-prompt")
    check("prompt buffer exists", pbuf ~= nil, "got=" .. tostring(pbuf))
    if not pbuf then
        return
    end

    local session = require("pi.sessions.manager").get()
    check("session created", session ~= nil)
    if not session or not session.chat then
        return
    end
    local chat = session.chat
    if chat._agent then
        chat._agent.send = function() end -- hermetic: never call the model
    end

    local layout = chat._layout
    local hwin, pwin = layout:history_win(), layout:prompt_win()
    check("history and prompt windows valid", hwin ~= nil and pwin ~= nil)
    if not hwin or not pwin then
        return
    end
    local hbuf = vim.api.nvim_win_get_buf(hwin)
    pbuf = vim.api.nvim_win_get_buf(pwin)

    -- Stub the public cycle entry point so a keypress is observable without any
    -- RPC/provider traffic. Restored after the body.
    pi_mod.cycle_thinking_level = function()
        counter.cycles = counter.cycles + 1
    end

    -- Mapping contract on the prompt buffer: insert + normal `<Tab>`, callback
    -- function, non-expr, exact desc.
    for _, mode in ipairs({ "i", "n" }) do
        local m = find_buf_map(pbuf, mode, "<Tab>")
        check(
            ("prompt buffer has buffer-local <Tab> in %s mode"):format(mode),
            m ~= nil,
            "maps="
                .. vim.inspect(vim.tbl_map(function(x)
                    return x.lhs
                end, vim.api.nvim_buf_get_keymap(pbuf, mode)))
        )
        if m then
            check(
                ("prompt %s <Tab> desc is `π: cycle thinking level`"):format(mode),
                m.desc == "π: cycle thinking level",
                "got=" .. vim.inspect(m.desc)
            )
            check(
                ("prompt %s <Tab> callback is a function"):format(mode),
                type(m.callback) == "function",
                "got=" .. type(m.callback)
            )
            check(
                ("prompt %s <Tab> is non-expr"):format(mode),
                m.expr == 0 or m.expr == nil,
                "expr=" .. tostring(m.expr)
            )
        end
    end

    -- History buffer normal `<Tab>` keeps its block-toggle mapping.
    local hm = find_buf_map(hbuf, "n", "<Tab>")
    check("history buffer has normal <Tab>", hm ~= nil)
    if hm then
        check(
            "history normal <Tab> keeps its block-toggle desc",
            hm.desc == "Toggle block under cursor",
            "got=" .. vim.inspect(hm.desc)
        )
    end

    -- Focus the prompt and settle any scheduled startinsert, then force normal
    -- mode so the insert test's leading `i` actually enters insert.
    vim.api.nvim_set_current_win(pwin)
    drain()
    vim.cmd("stopinsert")
    vim.wait(2000, function()
        return vim.api.nvim_get_mode().mode == "n"
    end, 20)

    -- Insert mode: `i<Tab>XY` in ONE feedkeys call (G5). Cursor at col 0 of
    -- "abc" => `XY` lands before it; `<Tab>` cycles once and inserts no tab.
    counter.cycles = 0
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "abc" })
    vim.api.nvim_win_set_cursor(pwin, { 1, 0 })
    feed("i" .. vim.keycode("<Tab>") .. "XY")
    vim.wait(10000, function()
        return counter.cycles > 0 and text_of(pbuf):find("XY", 1, true) ~= nil
    end, 20)
    drain()
    check("insert <Tab> cycles thinking level exactly once", counter.cycles == 1, "got=" .. counter.cycles .. " want=1")
    check(
        "insert <Tab> leaves no tab byte in the prompt",
        not text_of(pbuf):find("\t", 1, true),
        "got=" .. vim.inspect(lines_of(pbuf))
    )
    check(
        "insert <Tab> keeps surrounding text intact (XYabc)",
        text_of(pbuf) == "XYabc",
        "got=" .. vim.inspect(lines_of(pbuf)) .. " want=[XYabc]"
    )
    check(
        "insert <Tab> inserts no raw keycode garbage",
        not text_of(pbuf):find("\128", 1, true),
        "got=" .. vim.inspect(text_of(pbuf))
    )

    -- Normal mode: leave insert, reset the counter, press a single <Tab>. It
    -- must cycle once and leave the buffer byte-identical.
    feed(vim.keycode("<Esc>"))
    vim.wait(10000, function()
        return vim.api.nvim_get_mode().mode == "n"
    end, 20)
    counter.cycles = 0
    vim.api.nvim_set_current_win(pwin)
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "abc" })
    vim.api.nvim_win_set_cursor(pwin, { 1, 0 })
    feed(vim.keycode("<Tab>"))
    vim.wait(10000, function()
        return counter.cycles > 0
    end, 20)
    drain()
    check("normal <Tab> cycles thinking level exactly once", counter.cycles == 1, "got=" .. counter.cycles .. " want=1")
    check(
        "normal <Tab> leaves prompt buffer unchanged (no tab inserted)",
        text_of(pbuf) == "abc" and not text_of(pbuf):find("\t", 1, true),
        "got=" .. vim.inspect(lines_of(pbuf)) .. " want=[abc]"
    )

    -- Prompt-only: a fresh non-prompt buffer still treats <Tab> as literal text.
    -- `new` (not nvim_set_current_buf on a winfixbuf pi window) gives a clean
    -- scratch buffer. Reset the counter first so any cycle is unambiguous.
    counter.cycles = 0
    vim.cmd("new")
    feed("i" .. vim.keycode("<Tab>") .. "XY")
    vim.wait(10000, function()
        return text_of(vim.api.nvim_get_current_buf()):find("XY", 1, true) ~= nil
    end, 20)
    drain()
    local other = vim.api.nvim_get_current_buf()
    local other_text = text_of(other)
    check("non-prompt <Tab> does NOT cycle thinking level", counter.cycles == 0, "got=" .. counter.cycles .. " want=0")
    check(
        "non-prompt insert <Tab> still inserts a tab character",
        other_text:find("\t", 1, true) ~= nil and other_text:find("XY", 1, true) ~= nil,
        "got=" .. vim.inspect(lines_of(other))
    )
end)

if pi_mod and orig_cycle_thinking_level then
    pi_mod.cycle_thinking_level = orig_cycle_thinking_level
end

if not ok_body then
    check("e2e body completed without error", false, tostring(err))
end

-- G18: no model call => no transcript. A run that polluted the user's sessions
-- dir (or left a session behind in the temp agent dir) fails here.
local real_sessions_after = count_jsonl(real_sessions_dir)
check(
    "G18: real sessions dir jsonl count unchanged",
    real_sessions_after == real_sessions_before,
    ("got=%d want=%d delta=%+d dir=%s"):format(
        real_sessions_after,
        real_sessions_before,
        real_sessions_after - real_sessions_before,
        real_sessions_dir
    )
)
local temp_jsonl = vim.fn.globpath(agent_dir, "**/*.jsonl", false, true)
check(
    "G18: temp agent dir has no session transcript",
    #temp_jsonl == 0,
    ("got=%d want=0 dir=%s%s"):format(
        #temp_jsonl,
        agent_dir,
        #temp_jsonl > 0 and (" files=" .. vim.inspect(temp_jsonl)) or ""
    )
)

if #failures > 0 then
    print("PROMPT TAB E2E: " .. #failures .. " failed — " .. table.concat(failures, ", "))
    vim.cmd("cq 1")
else
    print("PROMPT TAB E2E: ALL GREEN")
    vim.cmd("cq 0")
end
