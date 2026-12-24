-- Headless e2e: the fresh-context loop title trigger, through the REAL pi RPC
-- backend and the bundled `extensions/title.ts`.
--
-- WHY: a fresh-context loop (`pi.loop` context=fresh) runs every round in a
-- child session, so its parent never completes a turn and the title extension's
-- `turn_end` / `agent_settled` phases never fire — :PiSessions would show
-- `(unnamed)` for the whole loop. `lua/pi/loop.lua` therefore sends the loop
-- prompt as a private RPC prompt prefixed with `LOOP_TITLE_TRIGGER_PREFIX`, and
-- the extension's `input` handler consumes it (`{ action: "handled" }`) and
-- drafts a title out of band. This script proves the CONSUMPTION half against a
-- real backend: the trigger must never become a user message and never start a
-- run. (The generation half needs a provider; it is covered by the pure prompt
-- tests in `extensions/title-core.test.ts` and the unit specs.)
--
-- Assertions, all behavioural (RPC stream + session JSONL as ground truth):
--   A1 a trigger prompt answers `success: true` with `disposition: "handled"`
--      — a plain prompt would answer "started", so this is the extension's gate
--   A2 `get_state.messageCount` stays 0 and `get_messages` stays empty: no user
--      message and no assistant reply were appended
--   A3 no agent lifecycle event (`agent_start`, `turn_start`, `message_*`,
--      `turn_end`, `agent_end`, `agent_settled`) fires for the trigger
--   A4 the session JSONL (when pi wrote one) carries no user/assistant message
--   A5 a trigger with `title.enabled=false` is consumed too — the frontend
--      signal must never leak into the conversation just because generation is
--      off
--   A6 with title enabled and the session ALREADY named, a trigger is consumed
--      and the name is left alone (no overwrite, no regeneration)
--
-- `title.enabled` is false for A1-A4 and A6 uses a pre-named session, so no
-- model call is ever attempted: this script needs the pi binary only.
--
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/title_trigger_e2e.lua
-- Isolated before the first `require("pi…")` (G17/G18): `isolate_env` points
-- PI_CODING_AGENT_DIR at a temp dir (children inherit it) and the guard checks
-- the real agent dir afterwards; each backend also gets its own --session-dir.

local deps = require("e2e_deps")
deps.require_executable("pi", "the pi binary is required to run the RPC backend")

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local TRIGGER_PREFIX = "__pi2_internal_loop_title__ "
local PLUGIN_ROOT = vim.fn.fnamemodify(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"), ":h:h")
local TITLE_EXTENSION = PLUGIN_ROOT .. "/extensions/title.ts"
local RUN_ROOT = vim.fn.tempname() .. "-title-trigger"

-- A trigger must be consumed whatever the config says, so the run needs no
-- provider: generation is disabled for the message-level assertions.
assert(vim.fn.filereadable(TITLE_EXTENSION) == 1, "missing bundled extension: " .. TITLE_EXTENSION)
vim.fn.mkdir(RUN_ROOT, "p")
local TITLE_DISABLED_FILE = RUN_ROOT .. "/title-disabled.json"
local TITLE_ENABLED_FILE = RUN_ROOT .. "/title-enabled.json"
do
    local f = assert(io.open(TITLE_DISABLED_FILE, "w"))
    f:write(vim.json.encode({ enabled = false }))
    f:close()
    f = assert(io.open(TITLE_ENABLED_FILE, "w"))
    f:write(vim.json.encode({ enabled = true, maxChars = 40, maxWidth = 32, avoidSiblings = 0, refine = false }))
    f:close()
end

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

---@param list string[]
---@param value string
---@return boolean
local function contains(list, value)
    for _, item in ipairs(list) do
        if item == value then
            return true
        end
    end
    return false
end

---@param path string
---@return string?
local function read_file(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local text = f:read("*a")
    f:close()
    return text
end

-- ---------------------------------------------------------------------------
-- RPC backend (real `pi --mode rpc` + the bundled extension)
-- ---------------------------------------------------------------------------

---@class TitleTriggerE2EBackend
---@field job integer
---@field session_dir string
---@field events table[]
---@field stderr string

---@param name string
---@param title_file string
---@return TitleTriggerE2EBackend
local function start_backend(name, title_file)
    local session_dir = RUN_ROOT .. "/sessions-" .. name
    local cwd = RUN_ROOT .. "/cwd-" .. name
    vim.fn.mkdir(session_dir, "p")
    vim.fn.mkdir(cwd, "p")
    ---@type TitleTriggerE2EBackend
    local backend = { job = 0, session_dir = session_dir, events = {}, stderr = "" }
    local partial = { out = "" }
    local argv = {
        "pi",
        "--mode",
        "rpc",
        "--no-extensions",
        "-e",
        TITLE_EXTENSION,
        "--no-mcp",
        "--no-skills",
        "--no-prompt-templates",
        "--no-context-files",
        "--session-dir",
        session_dir,
    }
    backend.job = vim.fn.jobstart(argv, {
        cwd = cwd,
        env = { PI_NVIM_TITLE_FILE = title_file },
        on_stdout = function(_, data)
            if not data then
                return
            end
            data[1] = partial.out .. (data[1] or "")
            partial.out = data[#data] or ""
            for index = 1, #data - 1 do
                local line = (data[index] or ""):gsub("\r$", "")
                if line ~= "" then
                    local ok, decoded = pcall(vim.json.decode, line)
                    if ok and type(decoded) == "table" then
                        decoded._n = #backend.events + 1
                        backend.events[#backend.events + 1] = decoded
                    end
                end
            end
        end,
        on_stderr = function(_, data)
            if not data then
                return
            end
            backend.stderr = backend.stderr .. table.concat(data, "")
        end,
        stdout_buffered = false,
        stderr_buffered = false,
    })
    check(name .. ": backend process started", backend.job > 0)
    return backend
end

---@param backend TitleTriggerE2EBackend
---@param message table
local function send(backend, message)
    check("send " .. tostring(message.type), vim.fn.chansend(backend.job, vim.json.encode(message) .. "\n") > 0)
end

---@param backend TitleTriggerE2EBackend
---@param predicate fun(ev: table): boolean
---@param timeout_ms integer
---@param what string
---@return table?
local function wait_event(backend, predicate, timeout_ms, what)
    local found = nil
    local settled = vim.wait(timeout_ms, function()
        for _, ev in ipairs(backend.events) do
            if predicate(ev) then
                found = ev
                return true
            end
        end
        return false
    end, 20)
    if settled and found then
        return found
    end
    local seen = {}
    for _, ev in ipairs(backend.events) do
        seen[#seen + 1] = string.format("%d:%s", ev._n, tostring(ev.type))
    end
    print(("[debug] %s timed out; events=%s; stderr=%s"):format(what, table.concat(seen, ","), backend.stderr))
    return nil
end

---@param backend TitleTriggerE2EBackend
local function stop_backend(backend)
    pcall(vim.fn.chanclose, backend.job, "stdin")
    pcall(vim.fn.jobstop, backend.job)
    pcall(vim.fn.jobwait, { backend.job }, 5000)
end

--- `get_state` data (messageCount, sessionName) for one backend.
---@param backend TitleTriggerE2EBackend
---@param what string
---@return table?
local function get_state(backend, what)
    local since = #backend.events
    send(backend, { type = "get_state" })
    local response = wait_event(backend, function(ev)
        return ev.type == "response" and ev.command == "get_state" and ev._n > since
    end, 30000, what)
    if response == nil or response.success ~= true then
        return nil
    end
    return type(response.data) == "table" and response.data or nil
end

--- Every `message` periodic entry pi persisted in a backend's session dir.
---@param dir string
---@return table[]
local function persisted_messages(dir)
    local out = {}
    local names = vim.fn.isdirectory(dir) == 1 and vim.fn.readdir(dir) or {}
    table.sort(names)
    for _, name in ipairs(names) do
        if name:match("%.jsonl$") then
            local text = read_file(dir .. "/" .. name) or ""
            for line in text:gmatch("[^\n]+") do
                local ok, decoded = pcall(vim.json.decode, line)
                if ok and type(decoded) == "table" and decoded.type == "message" then
                    out[#out + 1] = decoded
                end
            end
        end
    end
    return out
end

--- Event types that would prove the trigger started an agent run.
local AGENT_EVENTS = {
    "agent_start",
    "turn_start",
    "message_start",
    "message_end",
    "turn_end",
    "agent_end",
    "agent_settled",
}

local function run()
    -- -----------------------------------------------------------------
    -- A1-A4: title disabled — the trigger is consumed, not conversed with.
    -- -----------------------------------------------------------------
    local disabled = start_backend("disabled", TITLE_DISABLED_FILE)
    local before = get_state(disabled, "disabled: initial get_state")
    check("disabled: backend answers get_state", before ~= nil, disabled.stderr)

    local since = #disabled.events
    send(disabled, { type = "prompt", message = TRIGGER_PREFIX .. "port the migration to the new driver" })
    local prompt_response = wait_event(disabled, function(ev)
        return ev.type == "response" and ev.command == "prompt" and ev._n > since
    end, 30000, "disabled: prompt response")
    check("disabled: prompt answered", prompt_response ~= nil, disabled.stderr)
    check(
        "A1 a trigger prompt is HANDLED (a plain prompt would be 'started')",
        prompt_response ~= nil
            and prompt_response.success == true
            and type(prompt_response.data) == "table"
            and prompt_response.data.disposition == "handled",
        prompt_response and vim.inspect(prompt_response.data) or nil
    )

    local after = get_state(disabled, "disabled: get_state after the trigger")
    check(
        "A2 no user message was appended",
        after ~= nil and after.messageCount == 0,
        after and tostring(after.messageCount) or "no state"
    )
    check(
        "A2 the deterministic fallback names the session without an AI generation",
        after ~= nil and type(after.sessionName) == "string" and vim.startswith(after.sessionName, "Loop: "),
        after and vim.inspect(after.sessionName) or "no state"
    )

    -- A grace window: a run that started would announce itself immediately.
    vim.wait(1500, function()
        return false
    end, 20)
    local fired = {}
    for _, ev in ipairs(disabled.events) do
        if ev._n > since and contains(AGENT_EVENTS, tostring(ev.type)) then
            fired[#fired + 1] = tostring(ev.type)
        end
    end
    check("A3 no agent lifecycle event fired for the trigger", #fired == 0, table.concat(fired, ","))
    local user_messages = {}
    for _, entry in ipairs(persisted_messages(disabled.session_dir)) do
        local message = entry.message
        if type(message) == "table" and (message.role == "user" or message.role == "assistant") then
            user_messages[#user_messages + 1] = tostring(message.role)
        end
    end
    check(
        "A4 no user/assistant message reached the session file",
        #user_messages == 0,
        table.concat(user_messages, ",")
    )
    stop_backend(disabled)

    -- -----------------------------------------------------------------
    -- A5: title disabled, a *second* trigger — still handled, still silent.
    -- (Guards against a "first one only" implementation.)
    -- -----------------------------------------------------------------
    local repeat_backend = start_backend("repeat", TITLE_DISABLED_FILE)
    local repeat_since = #repeat_backend.events
    send(repeat_backend, { type = "prompt", message = TRIGGER_PREFIX .. "second loop prompt" })
    local first_handled = wait_event(repeat_backend, function(ev)
        return ev.type == "response" and ev.command == "prompt" and ev._n > repeat_since
    end, 30000, "repeat: first trigger")
    check(
        "A5 the first trigger is handled",
        first_handled ~= nil and first_handled.data ~= nil and first_handled.data.disposition == "handled",
        first_handled and vim.inspect(first_handled.data) or nil
    )
    repeat_since = #repeat_backend.events
    send(repeat_backend, { type = "prompt", message = TRIGGER_PREFIX .. "another loop prompt" })
    local second_handled = wait_event(repeat_backend, function(ev)
        return ev.type == "response" and ev.command == "prompt" and ev._n > repeat_since
    end, 30000, "repeat: second trigger")
    check(
        "A5 every trigger is handled",
        second_handled ~= nil and second_handled.data ~= nil and second_handled.data.disposition == "handled",
        second_handled and vim.inspect(second_handled.data) or nil
    )
    local repeat_state = get_state(repeat_backend, "repeat: get_state")
    check("A5 repeated triggers append no messages", repeat_state ~= nil and repeat_state.messageCount == 0)
    stop_backend(repeat_backend)

    -- -----------------------------------------------------------------
    -- A6: title ENABLED but the session is already named — consumed, no
    -- overwrite, no model call (readName() is non-empty, so generate() is
    -- skipped).
    -- -----------------------------------------------------------------
    local named = start_backend("named", TITLE_ENABLED_FILE)
    send(named, { type = "set_session_name", name = "Existing user title" })
    local name_response = wait_event(named, function(ev)
        return ev.type == "response" and ev.command == "set_session_name"
    end, 30000, "named: set_session_name")
    check("A6 the session was pre-named", name_response ~= nil and name_response.success == true, named.stderr)

    local named_since = #named.events
    send(named, { type = "prompt", message = TRIGGER_PREFIX .. "should not rename me" })
    local named_prompt = wait_event(named, function(ev)
        return ev.type == "response" and ev.command == "prompt" and ev._n > named_since
    end, 30000, "named: trigger response")
    check(
        "A6 a trigger on a named session is still handled",
        named_prompt ~= nil and named_prompt.data ~= nil and named_prompt.data.disposition == "handled",
        named_prompt and vim.inspect(named_prompt.data) or nil
    )
    local named_state = get_state(named, "named: get_state after the trigger")
    check(
        "A6 the existing name is not overwritten",
        named_state ~= nil and named_state.sessionName == "Existing user title",
        named_state and vim.inspect(named_state.sessionName) or "no state"
    )
    check("A6 no message was appended", named_state ~= nil and named_state.messageCount == 0)
    vim.wait(1000, function()
        return false
    end, 20)
    local renamed = false
    for _, ev in ipairs(named.events) do
        if ev._n > named_since and ev.type == "session_info_changed" and ev.name ~= "Existing user title" then
            renamed = true
        end
    end
    check("A6 no second, generated name arrived", not renamed)
    stop_backend(named)
end

local ok_body, err = pcall(run)
if not ok_body then
    check("e2e body completed without error", false, tostring(err))
end

pcall(vim.fn.delete, RUN_ROOT, "rf")
local isolation_ok, isolation_err = pcall(isolate_env.check, iso)
check(
    "G18: no temp workspace written into the real agent dir",
    isolation_ok,
    isolation_ok and nil or tostring(isolation_err)
)

if #failures > 0 then
    print("TITLE TRIGGER E2E: " .. #failures .. " failed — " .. table.concat(failures, ", "))
    vim.cmd("cq 1")
else
    print("TITLE TRIGGER E2E: ALL GREEN")
    vim.cmd("cq 0")
end
