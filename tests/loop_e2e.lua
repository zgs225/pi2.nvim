-- Headless e2e: timed loops through the real plugin Chat/session path, with
-- `_agent.send` stubbed (no model call / no transcript) and an injected clock.
--
-- Covers: `/loop` local interception in the prompt, first round submission,
-- loop history label, auto-opened Loops panel, the real manager `agent_settled`
-- hook advancing to the next due round, second submission at the injected due
-- time, `/loop stop` removing the loop and closing an auto-opened panel, and
-- `pi.stop()` clearing loops through the session lifecycle.
--
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/loop_e2e.lua
-- Isolated (G17/G18) before `require("pi")`; the real sessions dir is counted
-- before/after and the temp agent dir must contain no *.jsonl (stubbed send).

local real_sessions_dir = vim.fn.expand("~/.pi/agent/sessions")
--- @param dir string
--- @return integer
local function count_jsonl(dir)
    return #vim.fn.globpath(dir, "**/*.jsonl", false, true)
end

local real_sessions_before = count_jsonl(real_sessions_dir)
local agent_dir = vim.fn.tempname()

vim.env.PI_CODING_AGENT_DIR = agent_dir
vim.env.PI_OFFLINE = "1"
vim.env.PI_NVIM_BG_TASKS_FILE = nil
require("pi.prompt_history")._set_base_dir(vim.fn.tempname())
require("pi.draft")._set_path(vim.fn.tempname() .. "/draft.txt")

local failures = {}

---@param name string
---@param ok boolean
---@param detail? string
local function check(name, ok, detail)
    print(string.format("[%s] %s%s", ok and "PASS" or "FAIL", name, detail and (" — " .. detail) or ""))
    if not ok then
        failures[#failures + 1] = name
    end
end

---@param ft string
---@return integer?
local function find_buf(ft)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[b].filetype == ft then
            return b
        end
    end
end

---@param buf integer
---@return string
local function buffer_text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

---@param pred fun(): boolean
---@param ms? integer
---@return boolean
local function wait_until(pred, ms)
    return vim.wait(ms or 10000, pred, 20)
end

local ok_body, err = pcall(function()
    require("pi").show({ layout = "side" })
    wait_until(function()
        return find_buf("pi-chat-prompt") ~= nil and find_buf("pi-chat-history") ~= nil
    end)

    local session = require("pi.sessions.manager").get()
    check("session created", session ~= nil)
    if not session or not session.chat then
        return
    end
    local chat = session.chat
    local sent, callbacks = {}, {}
    chat._agent.send = function(cmd, cb)
        sent[#sent + 1] = cmd
        callbacks[#callbacks + 1] = cb
        return true
    end

    local Loop = require("pi.loop")
    local Loops = require("pi.ui.loops")
    local clock = 5000000
    Loop._reset()
    Loop._set_clock(function()
        return clock
    end)

    local pbuf = chat._prompt:buf()
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop 5m check deploy" })
    chat:_send_message(nil)

    check(
        "first loop prompt submitted",
        wait_until(function()
            return #sent == 1
        end),
        "got=" .. #sent .. " want=1"
    )
    check("prompt was cleared by the local /loop command", chat._prompt:text() == "")
    if #sent < 1 then
        return
    end
    check("submitted command is a prompt", sent[1].type == "prompt", "got=" .. tostring(sent[1].type))
    check(
        "submitted text matches the loop prompt",
        sent[1].message == "check deploy",
        "got=" .. tostring(sent[1].message)
    )

    local loops = Loop.list(session)
    check("one loop registered", #loops == 1, "got=" .. #loops)
    if #loops ~= 1 then
        return
    end
    local id = loops[1].id
    check("loop is running its first round", loops[1].state == "running", "got=" .. loops[1].state)

    local history_buf = find_buf("pi-chat-history")
    check("history buffer exists", history_buf ~= nil)
    if history_buf then
        check(
            "history renders the loop prompt",
            wait_until(function()
                return buffer_text(history_buf):find("check deploy", 1, true) ~= nil
            end)
        )
        check(
            "history renders the loop tag",
            wait_until(function()
                return buffer_text(history_buf):find("loop " .. id .. " · #1", 1, true) ~= nil
            end),
            "id=" .. id
        )
    end

    local tab = vim.api.nvim_get_current_tabpage()
    check(
        "auto-opened Loops panel",
        wait_until(function()
            return Loops.win(tab) ~= nil
        end)
    )
    local panel_win = Loops.win(tab)
    if panel_win then
        local pfbuf = vim.api.nvim_win_get_buf(panel_win)
        check(
            "panel shows the pi-loops filetype",
            vim.bo[pfbuf].filetype == "pi-loops",
            "got=" .. tostring(vim.bo[pfbuf].filetype)
        )
    end

    ---@return string
    local function panel_text()
        local win = Loops.win(tab)
        if not win or not vim.api.nvim_win_is_valid(win) then
            return ""
        end
        return buffer_text(vim.api.nvim_win_get_buf(win))
    end

    -- Complete the first RPC response and settle through the real manager hook.
    callbacks[1]({ success = true, data = { disposition = "started" } })
    vim.wait(50)
    local manager = require("pi.sessions.manager")
    manager.handle_event(session, { type = "agent_settled", aborted = false })

    check(
        "manager settle returns the loop to waiting",
        wait_until(function()
            local s = Loop.status(session, id)
            return s ~= nil and s.state == "waiting"
        end)
    )
    local waiting = Loop.status(session, id)
    check(
        "next due is interval after settle",
        waiting.next_due_at == clock + 300000,
        ("got=%s want=%s"):format(tostring(waiting.next_due_at), tostring(clock + 300000))
    )
    check(
        "panel row uses the injected loop clock (next in 5m)",
        wait_until(function()
            return panel_text():find("next in 5m", 1, true) ~= nil
        end),
        "panel=" .. panel_text()
    )
    check(
        "panel row does not report the waiting loop as due now",
        panel_text():find("due now", 1, true) == nil,
        "panel=" .. panel_text()
    )

    -- Advance the injected clock without sleeping: the panel countdown must
    -- follow the same clock the core loop uses.
    clock = clock + 60000
    Loops.request_refresh(tab)
    check(
        "panel countdown follows the injected clock after advance",
        wait_until(function()
            return panel_text():find("next in 4m", 1, true) ~= nil
        end),
        "panel=" .. panel_text()
    )

    -- Advance the injected clock to the due time and start round 2.
    clock = waiting.next_due_at
    Loop._tick(clock)
    check(
        "second loop prompt submitted at the due time",
        wait_until(function()
            return #sent == 2
        end),
        "got=" .. #sent .. " want=2"
    )
    if #sent >= 2 then
        check(
            "second submitted iteration is the same loop",
            sent[2].type == "prompt" and sent[2].message == "check deploy"
        )
        if history_buf then
            check(
                "history tags round 2",
                wait_until(function()
                    return buffer_text(history_buf):find("loop " .. id .. " · #2", 1, true) ~= nil
                end)
            )
        end
        callbacks[2]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        check(
            "second settle returns to waiting",
            wait_until(function()
                local s = Loop.status(session, id)
                return s ~= nil and s.state == "waiting"
            end)
        )
    end

    -- Stop from the prompt: removes the loop and auto-closes the panel.
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. id })
    chat:_send_message(nil)
    check(
        "stopping via /loop removes the loop",
        wait_until(function()
            return #Loop.list(session) == 0
        end),
        "got=" .. #Loop.list(session) .. " want=0"
    )
    check(
        "auto-opened panel closes after the last loop is stopped",
        wait_until(function()
            return Loops.win(tab) == nil
        end)
    )

    -- Lifecycle: starting another loop and stopping the session clears loops.
    local extra = assert(Loop.start(session, { prompt = "cleanup", interval = "5m" }))
    check("second loop created for lifecycle check", extra ~= nil and #Loop.list(session) == 1)
    require("pi").stop()
    check(
        "pi.stop() clears the session's loops",
        wait_until(function()
            return #Loop.list(session) == 0
        end),
        "got=" .. #Loop.list(session) .. " want=0"
    )
end)

if not ok_body then
    check("e2e body completed without error", false, tostring(err))
end

pcall(function()
    require("pi.ui.loops")._reset()
end)
pcall(function()
    require("pi.loop")._reset()
end)

-- G18: stubbed send => no transcript.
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
    ("got=%d want=0 dir=%s"):format(#temp_jsonl, agent_dir)
)

if #failures > 0 then
    print("LOOP E2E: " .. #failures .. " failed — " .. table.concat(failures, ", "))
    vim.cmd("cq 1")
else
    print("LOOP E2E: ALL GREEN")
    vim.cmd("cq 0")
end
