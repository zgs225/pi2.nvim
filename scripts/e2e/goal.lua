-- Headless e2e: the bundled `/goal` backend extension, against a REAL
-- `pi --mode rpc` child and a scripted fake OpenAI-compatible provider.
--
-- `extensions/goal.ts` turns one objective into a self-driving loop: it starts
-- a goal turn (a `pi.sendMessage` custom message `pi2_goal_turn`), waits for
-- `agent_settled`, then asks a SECOND, independent model call (no tools) for a
-- JSON verdict `{verdict: done|continue|blocked, reason, evidence[], progress,
-- next_step?}`, optionally runs the `--verify` shell command on `done`, and
-- either continues (starting the next turn itself, with no user prompt), pauses
-- on a guardrail, or settles as achieved/blocked.
--
-- Nothing in this file mocks the extension or the agent loop: the assertions
-- are made on (a) the session JSONL (custom entries `pi2_goal_state` /
-- `pi2_goal_digest` and custom messages `pi2_goal_turn`), (b) the RPC event
-- stream (`entry_appended`, `extension_ui_request` notify/setStatus/confirm),
-- and (c) the exact HTTP bodies the fake provider received — which is how the
-- script proves what the model was told and in which order.
--
-- Scenarios:
--   S1  full autonomous loop: `/goal <obj> --done ... --turns 3 --verify
--       'test -f goal-marker.txt'`; goal turn 1 calls the bash tool to create
--       the marker and reports it, evaluator 1 says `continue`, goal turn 2
--       confirms and evaluator 2 says `done`, verify passes -> `achieved`.
--       Asserts: the `/goal` command is an extension command (`handled`), the
--       startup digest, one goal turn message per turn with details, turns_used
--       1 -> 2, history continue+done, evaluator usage recorded, verify ran in
--       the session cwd, NO further turn after achieved, and that evaluator
--       requests carry no tools while agent requests do.
--   S2  verify gate: the evaluator says `done` while `--verify` fails, so the
--       verdict is rewritten to `continue` (never settled as achieved), the
--       failure text reaches the NEXT goal turn, verify runs exactly once (only
--       the `done` verdict triggers it) and the budget guardrail pauses at
--       `3/3` with `paused_reason: budget_exhausted`.
--   S3  guardrails and commands: `default_turns` from the runtime
--       `PI_NVIM_GOAL_FILE` JSON (`1`), budget pause, no auto-continue while
--       paused, `/goal pause|resume|status|history` notifications (resume
--       refused while the budget is exhausted), the internal `__update` patch
--       raising the budget, resume + automatic turn 2 -> `achieved`, then
--       `/goal clear` behind an RPC `confirm` -> goal null.
--   S4  recovery: a fresh process resumes a session truncated at an ACTIVE
--       goal, so `session_start` re-emits `pi2_goal_digest` with
--       `paused(recovered)` and starts no turn.
--   S5  `enabled: false` in the runtime JSON: the extension registers nothing
--       (no `/goal` command, no digest, no state entries).
--   S6  goal-only session gets an auto title: with `title.ts` loaded alongside
--       `goal.ts` (runtime JSON pins the fake model, `refine: false`,
--       `avoidSiblings: 0`), `/goal ...` leaves the transcript with no
--       `role:"user"` message; the one title request carries the objective
--       text and no tools, and records `pi2_title` (`source:"auto"`,
--       `phase:"first"`, the fake title) while pi persists `session_info.name`.
--   S7  digest rule: a goal-less session writes exactly one `{goal:null}`
--       digest at startup; resuming it writes no further digest (count stays
--       1); resuming an ACHIEVED goal still emits a digest carrying that goal.
--   S8  `/tree` branch switch: from a settled ACHIEVED session (goal.ts +
--       tree.ts), the `/tree <pre-goal-id> none` bridge moves the leaf back to
--       a point before the goal, whose branch already ends on a `{goal:null}`
--       digest: a fresh `{goal:null}` digest is still appended (total +1), the
--       active branch folds to no goal, and `/goal status` reports no goal.
--   S19 long multiline objective: `/goal <9030-char fixture>` (fenced code
--       block with bare `--vad-only` / `--input/--output`) starts, the
--       objective is persisted byte-for-byte, and the goal-turn / evaluator
--       prompts carry the objective tail (no 2000-char clip, no >4000 cap,
--       no unknown-flag rejection, no newline collapse).
--
-- Hermetic: random port, temp `PI_CODING_AGENT_DIR`, temp session dirs, temp
-- workspaces; no account and no network. Needs the pi binary only:
--
--   make e2e-goal
--   (nvim --headless -u tests/minimal_init.lua -l scripts/e2e/goal.lua)

local uv = vim.uv

local PLUGIN_ROOT = vim.fn.fnamemodify(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"), ":h:h:h")
local GOAL_EXTENSION = PLUGIN_ROOT .. "/extensions/goal.ts"
local RUN_ROOT = vim.fn.tempname() .. "-goal-e2e"

local PROVIDER = "e2egoal"
local MODEL_ID = "e2e-model"

io.stdout:setvbuf("no")
local run_started = uv.hrtime()
local last_step = run_started

---@return number elapsed seconds since the previous step marker
local function step(name)
    local t = uv.hrtime()
    print(string.format("[step] %-70s +%6.2fs (total %7.2fs)", name, (t - last_step) / 1e9, (t - run_started) / 1e9))
    last_step = t
end

---@param cond boolean
---@param msg string
---@param ctx? table
local function check(cond, msg, ctx)
    if cond then
        return
    end
    local detail = ""
    if ctx ~= nil then
        detail = " | ctx=" .. vim.inspect(ctx, { newline = " ", indent = "" })
    end
    error(msg .. detail, 0)
end

---@param path string
---@return string?
local function read_file(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local content = f:read("*a")
    f:close()
    return content
end

---@param path string
---@param content string
local function write_file(path, content)
    local f = assert(io.open(path, "w"))
    f:write(content)
    f:close()
end

--- JSON null decodes to `vim.NIL`, not `nil`.
---@param value unknown
---@return boolean
local function is_null(value)
    return value == nil or value == vim.NIL
end

---@param list string[]
---@param needle string
---@return string?
local function any_contains(list, needle)
    for _, item in ipairs(list) do
        if type(item) == "string" and item:find(needle, 1, true) then
            return item
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Scripted fake provider (OpenAI chat-completions, streamed).
-- ---------------------------------------------------------------------------

---@return string
local function sse_headers()
    return table.concat({
        "HTTP/1.1 200 OK",
        "Content-Type: text/event-stream",
        "Cache-Control: no-cache",
        "Connection: close",
        "",
        "",
    }, "\r\n")
end

---@param delta_json string
---@param finish? string
---@return string
local function sse_chunk(delta_json, finish)
    local fr = finish and ('"' .. finish .. '"') or "null"
    return ('data: {"id":"chatcmpl-e2e","object":"chat.completion.chunk","created":0,"model":"%s","choices":[{"index":0,"delta":%s,"finish_reason":%s}]}\n\n'):format(
        MODEL_ID,
        delta_json,
        fr
    )
end

--- Final usage-only chunk, the shape `stream_options.include_usage` produces.
--- The evaluator's `evaluator_usage` is only recorded from this.
---@param prompt_tokens integer
---@param completion_tokens integer
---@return string
local function sse_usage_chunk(prompt_tokens, completion_tokens)
    return ('data: {"id":"chatcmpl-e2e","object":"chat.completion.chunk","created":0,"model":"%s","choices":[],"usage":{"prompt_tokens":%d,"completion_tokens":%d,"total_tokens":%d}}\n\n'):format(
        MODEL_ID,
        prompt_tokens,
        completion_tokens,
        prompt_tokens + completion_tokens
    )
end

---@param text string
---@param usage? { input: integer, output: integer }
---@return string
local function text_response(text, usage)
    local parts = {
        sse_headers(),
        sse_chunk(vim.json.encode({ role = "assistant", content = text })),
        sse_chunk("{}", "stop"),
    }
    if usage ~= nil then
        parts[#parts + 1] = sse_usage_chunk(usage.input, usage.output)
    end
    parts[#parts + 1] = "data: [DONE]\n\n"
    return table.concat(parts)
end

local call_seq = 0

--- Tool-call arguments are DOUBLE-encoded (a JSON string inside the JSON chunk).
---@param name string
---@param args table
---@return string
local function tool_call_response(name, args)
    call_seq = call_seq + 1
    local arguments = vim.json.encode(vim.json.encode(args))
    return sse_headers()
        .. sse_chunk(vim.json.encode({ role = "assistant", content = "" }))
        .. sse_chunk(
            ('{"tool_calls":[{"index":0,"id":"call_goal_%d","type":"function","function":{"name":"%s","arguments":%s}}]}'):format(
                call_seq,
                name,
                arguments
            )
        )
        .. sse_chunk("{}", "tool_calls")
        .. sse_usage_chunk(100, 10)
        .. "data: [DONE]\n\n"
end

---@param verdict { verdict: string, reason: string, evidence: string[], progress: boolean, next_step?: string }
---@return string
local function verdict_response(verdict)
    return text_response(vim.json.encode(verdict), { input = 480, output = 24 })
end

---@param content unknown
---@return string
local function content_text(content)
    if type(content) == "string" then
        return content
    end
    if type(content) ~= "table" then
        return ""
    end
    local parts = {}
    for _, block in ipairs(content) do
        if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
            parts[#parts + 1] = block.text
        end
    end
    return table.concat(parts, "\n")
end

---@class GoalE2ERequest
---@field n integer index into the provider's request log
---@field raw string the raw HTTP body (for the "no state in context" check)
---@field body table decoded body
---@field kind "goal"|"evaluator"|"title"|"other"
---@field turn integer? the goal turn number / evaluator turn number
---@field system string concatenated system messages
---@field user string the LAST user message
---@field tools integer number of tool declarations in the request
---@field last_role string? role of the last message

---@param body table
---@param raw string
---@return GoalE2ERequest
local function describe_request(body, raw)
    local system_chunks = {}
    for _, msg in ipairs(body.messages or {}) do
        if type(msg) == "table" and msg.role == "system" then
            system_chunks[#system_chunks + 1] = content_text(msg.content)
        end
    end
    local user = ""
    local users = {}
    local messages = body.messages or {}
    for index = #messages, 1, -1 do
        local msg = messages[index]
        if type(msg) == "table" and msg.role == "user" then
            users[#users + 1] = content_text(msg.content)
            if user == "" then
                user = content_text(msg.content)
            end
        end
    end
    local goal_prompt = ""
    for _, text in ipairs(users) do
        if text:find("automated goal turn #", 1, true) then
            goal_prompt = text
            break
        end
    end
    local last_message = messages[#messages]
    ---@type GoalE2ERequest
    local req = {
        n = 0,
        raw = raw,
        body = body,
        kind = "other",
        system = table.concat(system_chunks, "\n"),
        user = user,
        user_all = table.concat(users, "\n"),
        goal_prompt = goal_prompt,
        tools = type(body.tools) == "table" and #body.tools or 0,
        last_role = type(last_message) == "table" and last_message.role or nil,
    }
    if req.system:find("independent evaluator", 1, true) then
        req.kind = "evaluator"
        req.turn = tonumber(req.user:match("Turn:%s*(%d+)%s*/"))
    elseif (req.user .. "\n" .. req.system):find("You name coding-agent conversation sessions", 1, true) then
        req.kind = "title"
    else
        local turn = tonumber(goal_prompt:match("automated goal turn #(%d+)"))
        if turn ~= nil then
            req.kind = "goal"
            req.turn = turn
        end
    end
    return req
end

---@class GoalE2EProvider
---@field server? uv.uv_tcp_t
---@field requests GoalE2ERequest[]
---@field script fun(req: GoalE2ERequest): string
---@field delay? fun(req: GoalE2ERequest): integer

---@type GoalE2EProvider
local provider = {
    requests = {},
    script = function()
        return text_response("unexpected request")
    end,
}

---@return string
local function fallback_response()
    return text_response("provider script error")
end

---@return GoalE2EProvider
local function start_provider()
    local server = assert(uv.new_tcp())
    assert(server:bind("127.0.0.1", 0))
    provider.server = server
    assert(server:listen(32, function(err)
        if err then
            print("[provider] listen error: " .. tostring(err))
            return
        end
        local client = assert(uv.new_tcp())
        server:accept(client)
        local buffer = ""
        local answered = false
        client:read_start(function(read_err, chunk)
            if read_err or not chunk then
                pcall(client.close, client)
                return
            end
            buffer = buffer .. chunk
            local head_end = buffer:find("\r\n\r\n", 1, true)
            if not head_end then
                return
            end
            local head = buffer:sub(1, head_end - 1)
            local length = tonumber(head:match("[Cc]ontent%-[Ll]ength:%s*(%d+)")) or 0
            local body = buffer:sub(head_end + 4)
            if #body < length or answered then
                return
            end
            answered = true
            -- Scheduled out of the libuv fast context so `vim.json` is safe.
            vim.schedule(function()
                local ok, decoded = pcall(vim.json.decode, body)
                local answer
                local req = nil
                if not ok or type(decoded) ~= "table" then
                    print("[provider] undecodable request body")
                    answer = fallback_response()
                else
                    req = describe_request(decoded, body)
                    req.n = #provider.requests + 1
                    provider.requests[req.n] = req
                    print(
                        ("[provider] #%d %s turn=%s tools=%d last=%s"):format(
                            req.n,
                            req.kind,
                            tostring(req.turn),
                            req.tools,
                            tostring(req.last_role)
                        )
                    )
                    local scripted, result = pcall(provider.script, req)
                    answer = scripted and result or fallback_response()
                    if not scripted then
                        print("[provider] script error: " .. tostring(result))
                    end
                end
                local function finish()
                    pcall(client.write, client, answer, function()
                        pcall(client.close, client)
                    end)
                end
                local delay_ms = 0
                if req ~= nil and type(provider.delay) == "function" then
                    local ok_delay, ms = pcall(provider.delay, req)
                    if ok_delay and type(ms) == "number" and ms > 0 then
                        delay_ms = ms
                    end
                end
                if delay_ms > 0 then
                    vim.defer_fn(finish, delay_ms)
                else
                    finish()
                end
            end)
        end)
    end))
    return provider
end

-- ---------------------------------------------------------------------------
-- Fixtures: isolated agent dir, runtime goal config, temp workspaces.
-- ---------------------------------------------------------------------------

---@param agent_dir string
---@param port integer
local function write_agent_dir(agent_dir, port)
    vim.fn.mkdir(agent_dir, "p")
    local models = {
        providers = {
            [PROVIDER] = {
                name = "E2EGoal",
                baseUrl = ("http://127.0.0.1:%d/v1"):format(port),
                apiKey = "sk-e2e-test",
                api = "openai-completions",
                models = {
                    {
                        id = MODEL_ID,
                        name = "E2E Model",
                        contextWindow = 200000,
                        maxTokens = 4096,
                        cost = { input = 0, output = 0, cacheRead = 0, cacheWrite = 0 },
                        compat = { supportsMidConvoSystemMessages = true },
                    },
                },
            },
        },
    }
    write_file(agent_dir .. "/models.json", vim.json.encode(models))
    -- Pin the isolated default model to the fake provider so a fresh session
    -- (or one reset by switch_session) never resolves a real provider.
    write_file(agent_dir .. "/settings.json", vim.json.encode({ defaultProvider = PROVIDER, defaultModel = MODEL_ID }))
end

--- The runtime JSON the extension re-reads on every event (`PI_NVIM_GOAL_FILE`).
---@param name string
---@param config table
---@return string path
local function write_goal_config(name, config)
    local path = RUN_ROOT .. "/" .. name .. "-goal.json"
    write_file(path, vim.json.encode(config))
    return path
end

--- The runtime JSON the title extension re-reads (`PI_NVIM_TITLE_FILE`).
---@param name string
---@param config table
---@return string path
local function write_title_config(name, config)
    local path = RUN_ROOT .. "/" .. name .. "-title.json"
    write_file(path, vim.json.encode(config))
    return path
end

-- ---------------------------------------------------------------------------
-- RPC backend
-- ---------------------------------------------------------------------------

---@class GoalE2EBackend
---@field job integer
---@field session_dir string
---@field cwd string
---@field events table[] parsed stdout events (each tagged `_n`)
---@field stderr string

---@type GoalE2EBackend[]
local active_backends = {}

---@param opts { session_dir: string, cwd: string, goal_file: string?, title_file: string?, extra_extensions: string[]?, agent_dir: string }
---@return GoalE2EBackend
local function start_backend(opts)
    vim.fn.mkdir(opts.session_dir, "p")
    vim.fn.mkdir(opts.cwd, "p")
    ---@type GoalE2EBackend
    local backend = { job = 0, session_dir = opts.session_dir, cwd = opts.cwd, events = {}, stderr = "" }
    local env = vim.fn.environ()
    -- Hermetic: never inherit the developer's editor or parent-agent model
    -- environment. The parent pi exports PI_PROVIDER/PI_MODEL/API keys; a
    -- switch_session (or any pre-pin model lookup) would otherwise resolve a
    -- REAL provider instead of the scripted fake one.
    for key in pairs(env) do
        if
            key:match("^PI_")
            or key:match("^DEEPSEEK_")
            or key:match("^OPENAI_")
            or key:match("^ANTHROPIC_")
            or key:match("^GEMINI_")
            or key:match("^AGENT_")
            or key:match("_API_KEY$")
        then
            env[key] = nil
        end
    end
    env.PI_CODING_AGENT_DIR = opts.agent_dir
    env.PI_NVIM_GOAL_FILE = opts.goal_file
    if opts.title_file ~= nil then
        env.PI_NVIM_TITLE_FILE = opts.title_file
    end
    env.PI_OFFLINE = "1"
    local argv = {
        "pi",
        "--mode",
        "rpc",
        "--no-extensions",
        "-e",
        GOAL_EXTENSION,
    }
    for _, extension in ipairs(opts.extra_extensions or {}) do
        argv[#argv + 1] = "-e"
        argv[#argv + 1] = extension
    end
    for _, arg in ipairs({
        "--no-mcp",
        "--no-skills",
        "--no-prompt-templates",
        "--no-context-files",
        "--session-dir",
        opts.session_dir,
    }) do
        argv[#argv + 1] = arg
    end
    local partial = { out = "" }
    backend.job = vim.fn.jobstart(argv, {
        cwd = opts.cwd,
        env = env,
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
    check(backend.job > 0, "backend process started", { argv = GOAL_EXTENSION })
    active_backends[#active_backends + 1] = backend
    return backend
end

---@param backend GoalE2EBackend
---@param message table
local function send(backend, message)
    check(vim.fn.chansend(backend.job, vim.json.encode(message) .. "\n") > 0, "send " .. tostring(message.type))
end

---@param backend GoalE2EBackend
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
    end, 25)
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

---@param backend GoalE2EBackend
---@param message table
---@param command string
---@param timeout_ms integer
---@param what string
---@return table?
local function request(backend, message, command, timeout_ms, what)
    send(backend, message)
    return wait_event(backend, function(ev)
        return ev.type == "response" and ev.command == command and ev.id == message.id
    end, timeout_ms, what)
end

---@param backend GoalE2EBackend
local function stop_backend(backend)
    if backend.job and backend.job > 0 then
        pcall(vim.fn.chanclose, backend.job, "stdin")
        pcall(vim.fn.jobstop, backend.job)
        pcall(vim.fn.jobwait, { backend.job }, 5000)
        backend.job = 0
    end
end

local seq = 0

---@param backend GoalE2EBackend
---@param provider_name string
---@param model_id string
---@param what string
---@return table? response
local function pin_model(backend, provider_name, model_id, what)
    seq = seq + 1
    return request(backend, {
        id = ("set-model-%d"):format(seq),
        type = "set_model",
        provider = provider_name,
        modelId = model_id,
    }, "set_model", 30000, what)
end

---@param backend GoalE2EBackend
---@return table<string, table> by name
local function get_commands(backend)
    seq = seq + 1
    local res = request(
        backend,
        { id = ("commands-%d"):format(seq), type = "get_commands" },
        "get_commands",
        30000,
        "get_commands"
    )
    check(res ~= nil and res.success ~= false and type(res.data) == "table", "get_commands responded", {
        res = res,
        stderr = backend.stderr,
    })
    local by_name = {}
    for _, command in ipairs(res.data.commands or {}) do
        by_name[command.name] = command
    end
    return by_name
end

local prompt_seq = 0

--- Send a prompt (or an extension command, which is also a prompt) and return
--- the command response. `prompt_seq` is what the "no second user prompt"
--- assertions count.
---@param backend GoalE2EBackend
---@param message string
---@return table?
local function send_prompt(backend, message)
    prompt_seq = prompt_seq + 1
    return request(backend, {
        id = ("prompt-%d"):format(prompt_seq),
        type = "prompt",
        message = message,
    }, "prompt", 30000, "prompt: " .. message)
end

--- Send `/goal <command>` WITHOUT waiting for its response. A command that
--- opens a dialog only responds after the dialog is answered, so the caller
--- has to answer it first (`clear` asks for confirmation).
---@param backend GoalE2EBackend
---@param command string
---@return string id the prompt id to correlate the response with
local function send_goal_command_async(backend, command)
    prompt_seq = prompt_seq + 1
    local id = ("prompt-%d"):format(prompt_seq)
    send(backend, { id = id, type = "prompt", message = "/goal " .. command })
    return id
end

---@param backend GoalE2EBackend
---@param command string? the text after `/goal` (nil = bare `/goal`, which is `status`)
local function run_goal_command(backend, command)
    local message = command ~= nil and ("goal " .. command) or "goal"
    local res = send_prompt(backend, "/" .. message)
    check(res ~= nil and res.success ~= false, "/goal " .. tostring(command) .. " accepted", {
        res = res,
        stderr = backend.stderr,
    })
    check(
        type(res.data) == "table" and res.data.disposition == "handled",
        "an extension command is handled immediately (no model run starts)",
        { res = res }
    )
    return res
end

---@param backend GoalE2EBackend
---@param method string
---@param since? integer
---@return table[]
local function ui_requests(backend, method, since)
    local out = {}
    for _, ev in ipairs(backend.events) do
        if ev.type == "extension_ui_request" and ev.method == method and ev._n > (since or 0) then
            out[#out + 1] = ev
        end
    end
    return out
end

---@param backend GoalE2EBackend
---@return string[] every statusText the extension published
local function status_texts(backend)
    local out = {}
    for _, ev in ipairs(ui_requests(backend, "setStatus")) do
        if type(ev.statusText) == "string" then
            out[#out + 1] = ev.statusText
        end
    end
    return out
end

--- The status line is published right after the state entry is appended, so it
--- can trail the JSONL by an event; poll it instead of reading once.
---@param backend GoalE2EBackend
---@param needle string
---@param timeout_ms integer
---@return string?
local function wait_status(backend, needle, timeout_ms)
    local found = nil
    vim.wait(timeout_ms, function()
        for _, text in ipairs(status_texts(backend)) do
            if text:find(needle, 1, true) then
                found = text
                return true
            end
        end
        return false
    end, 25)
    if found == nil then
        print(
            ("[debug] status %q never arrived; statuses=%s"):format(needle, table.concat(status_texts(backend), " | "))
        )
    end
    return found
end

---@param backend GoalE2EBackend
---@return string[] every notify message the extension published
local function notify_messages(backend)
    local out = {}
    for _, ev in ipairs(ui_requests(backend, "notify")) do
        if type(ev.message) == "string" then
            out[#out + 1] = ev.message
        end
    end
    return out
end

---@param backend GoalE2EBackend
---@param needle string
---@param timeout_ms integer
---@param since? integer
---@return table?
local function wait_notify(backend, needle, timeout_ms, since)
    local found = nil
    vim.wait(timeout_ms, function()
        for _, ev in ipairs(ui_requests(backend, "notify", since)) do
            local message = type(ev.message) == "string" and ev.message or ""
            if message:find(needle, 1, true) then
                found = ev
                return true
            end
        end
        return false
    end, 25)
    if found == nil then
        local dump = {}
        for _, ev in ipairs(backend.events) do
            if ev.type == "extension_ui_request" then
                local text = type(ev.message) == "string" and ev.message
                    or tostring(ev.statusText or ev.title or ev.method)
                dump[#dump + 1] = string.format("%d:%s:%s", ev._n, tostring(ev.method), text:gsub("\n", " "))
            end
        end
        print(
            ("[debug] notify %q never arrived (since=%s); ui=%s"):format(
                needle,
                tostring(since),
                table.concat(dump, " | ")
            )
        )
    end
    return found
end

-- ---------------------------------------------------------------------------
-- Transcript (the session JSONL is ground truth)
-- ---------------------------------------------------------------------------

---@param session_dir string
---@return table[]
local function read_session(session_dir)
    local names = vim.fn.readdir(session_dir)
    table.sort(names)
    local entries = {}
    for _, name in ipairs(names) do
        if name:match("%.jsonl$") then
            local content = read_file(session_dir .. "/" .. name) or ""
            for line in content:gmatch("[^\n]+") do
                local ok, decoded = pcall(vim.json.decode, line)
                if ok and type(decoded) == "table" then
                    decoded._file = name
                    entries[#entries + 1] = decoded
                end
            end
        end
    end
    return entries
end

---@param session_dir string
---@return string?
local function first_session_file(session_dir)
    local names = vim.fn.readdir(session_dir)
    table.sort(names)
    for _, name in ipairs(names) do
        if name:match("%.jsonl$") then
            return session_dir .. "/" .. name
        end
    end
    return nil
end

--- Copy `source_file`'s JSONL lines to `dest`, stopping after the first line
--- whose decoded entry satisfies `predicate` (everything later is dropped, like
--- a session closed mid-loop / the moment a goal settled).
---@param source_file string
---@param dest string
---@param predicate fun(entry: table): boolean
---@param what string
---@return table entry the matching decoded entry
local function truncate_session_at(source_file, dest, predicate, what)
    local content = read_file(source_file) or ""
    local kept = {}
    local matched = nil
    for line in content:gmatch("[^\n]+") do
        local ok, decoded = pcall(vim.json.decode, line)
        if not ok or type(decoded) ~= "table" then
            break
        end
        kept[#kept + 1] = line
        if predicate(decoded) then
            matched = decoded
            break
        end
    end
    if matched == nil then
        error(what .. " | source=" .. source_file, 0)
    end
    write_file(dest, table.concat(kept, "\n") .. "\n")
    return matched
end

--- Send `switch_session` and return the event count from before the switch.
---@param backend GoalE2EBackend
---@param session_path string
---@param what string
---@return integer since event count before the switch
local function switch_session(backend, session_path, what)
    local since = #backend.events
    seq = seq + 1
    local res = request(backend, {
        id = ("switch-%d"):format(seq),
        type = "switch_session",
        sessionPath = session_path,
    }, "switch_session", 30000, what)
    check(res ~= nil and res.success ~= false, what, {
        res = res,
        stderr = backend.stderr,
    })
    return since
end

---@param entries table[]
---@param custom_type string
---@return table[]
local function custom_entries(entries, custom_type)
    local out = {}
    for _, entry in ipairs(entries) do
        if entry.type == "custom" and entry.customType == custom_type then
            out[#out + 1] = entry
        end
    end
    return out
end

---@param entries table[]
---@param custom_type string
---@return table[]
local function custom_messages(entries, custom_type)
    local out = {}
    for _, entry in ipairs(entries) do
        if entry.type == "custom_message" and entry.customType == custom_type then
            out[#out + 1] = entry
        end
    end
    return out
end

---@param entry table
---@return table?
local function entry_goal(entry)
    if type(entry) ~= "table" or type(entry.data) ~= "table" then
        return nil
    end
    local goal = entry.data.goal
    if is_null(goal) or type(goal) ~= "table" then
        return nil
    end
    return goal
end

--- Poll the JSONL until the LAST `pi2_goal_state` entry satisfies `predicate`
--- (the extension appends one state entry per transition, so the last one is
--- the current state).
---@param session_dir string
---@param predicate fun(goal: table?): boolean
---@param timeout_ms integer
---@param what string
---@return table? goal
local function wait_goal(session_dir, predicate, timeout_ms, what)
    local found = nil
    local last_entry = nil
    vim.wait(timeout_ms, function()
        local states = custom_entries(read_session(session_dir), "pi2_goal_state")
        last_entry = states[#states]
        local goal = entry_goal(last_entry)
        if goal ~= nil and predicate(goal) then
            found = goal
            return true
        end
        return false
    end, 50)
    if found == nil then
        print(
            ("[debug] %s: last state = %s"):format(
                what,
                vim.inspect(last_entry and last_entry.data, { newline = "", indent = "" })
            )
        )
    end
    return found
end

---@param text string
---@return string base64url (no padding) — the `__update` payload encoding
local function b64url(text)
    return (vim.base64.encode(text):gsub("%+", "-"):gsub("/", "_"):gsub("=", ""))
end

---@param requests GoalE2ERequest[]
---@param kind string
---@return GoalE2ERequest[]
local function requests_of_kind(requests, kind)
    local out = {}
    for _, req in ipairs(requests) do
        if req.kind == kind then
            out[#out + 1] = req
        end
    end
    return out
end

--- Requests the scenario produced, in arrival order.
---@param start_index integer #provider.requests before the scenario
---@return GoalE2ERequest[]
local function requests_since(start_index)
    local out = {}
    for index = start_index + 1, #provider.requests do
        out[#out + 1] = provider.requests[index]
    end
    return out
end

-- ---------------------------------------------------------------------------
-- S1: the full autonomous loop
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_full_loop(agent_dir)
    step("S1 full goal loop (tool call -> continue -> confirm -> done -> verify pass)")
    local session_dir = RUN_ROOT .. "/s1/sessions"
    local cwd = RUN_ROOT .. "/s1/cwd"
    vim.fn.mkdir(cwd, "p")
    vim.fn.delete(cwd .. "/goal-marker.txt")
    local marker = cwd .. "/goal-marker.txt"
    local goal_file = write_goal_config("s1", { enabled = true })

    local marker_at_evaluator = nil
    local start_index = #provider.requests
    provider.script = function(req)
        if req.kind == "goal" then
            if req.turn == 1 then
                if req.last_role == "tool" then
                    return text_response("Created goal-marker.txt with bash and confirmed it exists.")
                end
                return tool_call_response("bash", { command = "touch goal-marker.txt" })
            end
            return text_response("Confirmation: goal-marker.txt was created in the workspace and is still there.")
        end
        if req.kind == "evaluator" then
            if req.turn == 1 then
                marker_at_evaluator = uv.fs_stat(marker) ~= nil
                return verdict_response({
                    verdict = "continue",
                    reason = "the marker was just created; its existence is not yet confirmed",
                    evidence = { "toolCall bash touch goal-marker.txt", "assistant reported creating the marker" },
                    progress = true,
                    next_step = "Confirm that goal-marker.txt exists in the workspace.",
                })
            end
            return verdict_response({
                verdict = "done",
                reason = "the marker file was created and its existence confirmed",
                evidence = {
                    "turn 1 created goal-marker.txt with the bash tool",
                    "turn 2 confirmed goal-marker.txt is in the workspace",
                },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })

    -- Health: the injected extension really registered `/goal`.
    local commands = get_commands(backend)
    check(commands.goal ~= nil, "`/goal` is registered by the injected extension", { commands = commands })
    check(commands.goal.source == "extension", "`/goal` comes from an extension (not a prompt template)", {
        command = commands.goal,
    })
    step("`/goal` is listed by get_commands as an extension command")

    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model")
    check(pinned ~= nil and pinned.success ~= false, "the fake model is selected", { stderr = backend.stderr })

    local objective = "把 marker 文件创建出来"
    local res = send_prompt(
        backend,
        "/goal "
            .. objective
            .. " --done 'marker file exists and is verified' --turns 3 --verify 'test -f goal-marker.txt'"
    )
    check(res ~= nil and res.success ~= false, "the /goal command is accepted", { res = res, stderr = backend.stderr })
    check(
        res.data and res.data.disposition == "handled",
        "/goal is handled (no model run for the command itself)",
        { res = res }
    )

    local achieved = wait_goal(session_dir, function(goal)
        return goal.status == "achieved"
    end, 90000, "S1 goal achieved")
    check(achieved ~= nil, "S1 the goal reaches `achieved` without any further prompt", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    step("S1 goal achieved after 2 automatic turns")

    local entries = read_session(session_dir)

    -- Startup digest.
    local digests = custom_entries(entries, "pi2_goal_digest")
    check(#digests >= 1, "S1 `pi2_goal_digest` is emitted on session_start", { count = #digests })
    check(
        is_null(digests[1].data.goal),
        "S1 the startup digest carries no goal (fresh session)",
        { digest = digests[1].data }
    )
    check(digests[1].data.v == 1, "S1 the digest entry is versioned", { digest = digests[1].data })

    -- State entries: turns_used 1 -> 2, final achieved.
    local states = custom_entries(entries, "pi2_goal_state")
    check(#states >= 3, "S1 every transition is persisted as a `pi2_goal_state` entry", { count = #states })
    local turns_seen = {}
    for _, entry in ipairs(states) do
        local data = entry.data
        check(data.v == 1, "S1 state entries are versioned", { data = data })
        local keys = {}
        for key in pairs(data) do
            keys[#keys + 1] = key
        end
        table.sort(keys)
        check(
            table.concat(keys, ",") == "goal,v",
            "S1 a state entry holds only the documented v/goal fields",
            { keys = keys }
        )
        local goal = entry_goal(entry)
        if goal ~= nil then
            check(goal.id == achieved.id, "S1 every state entry names one goal id", { goal = goal })
            check(goal.objective == objective, "S1 the objective round-trips through the command parser", {
                objective = goal.objective,
            })
            check(goal.done_when == "marker file exists and is verified", "S1 --done round-trips", { goal = goal })
            check(goal.verify == "test -f goal-marker.txt", "S1 --verify round-trips", { goal = goal })
            check(goal.max_turns == 3, "S1 --turns round-trips", { goal = goal })
            turns_seen[#turns_seen + 1] = goal.turns_used
        end
    end
    local saw_one, saw_two = false, false
    for _, turns in ipairs(turns_seen) do
        if turns == 1 then
            saw_one = true
        elseif turns == 2 then
            saw_two = true
        elseif turns > 2 then
            error("S1 no turn beyond the two that were needed was started (saw " .. tostring(turns) .. ")", 0)
        end
    end
    check(saw_one and saw_two, "S1 turns_used goes 1 -> 2", { turns = turns_seen })

    local final = states[#states]
    check(entry_goal(final).turns_used == 2, "S1 the final state counts exactly 2 turns", { goal = entry_goal(final) })
    check(final.data.goal.status == "achieved", "S1 the final status is `achieved`", { goal = final.data.goal })
    check(
        final.data.goal.paused_reason == nil,
        "S1 an achieved goal carries no paused_reason",
        { goal = final.data.goal }
    )
    check(
        final.data.goal.last_verdict.verdict == "done",
        "S1 last_verdict is the evaluator's `done`",
        { last = final.data.goal.last_verdict }
    )
    check(#final.data.goal.history == 2, "S1 the history holds both verdicts", { history = final.data.goal.history })
    check(final.data.goal.history[1].verdict == "continue", "S1 history[1] is `continue`", {
        history = final.data.goal.history,
    })
    check(
        final.data.goal.history[2].verdict == "done",
        "S1 history[2] is `done`",
        { history = final.data.goal.history }
    )
    check(final.data.goal.history[2].turn == 2, "S1 the done verdict is charged to turn 2", {
        history = final.data.goal.history,
    })
    local usage = final.data.goal.evaluator_usage
    check(
        type(usage) == "table" and usage.input_tokens > 0 and usage.output_tokens > 0,
        "S1 evaluator token usage is recorded",
        { usage = usage }
    )
    step(
        ("S1 state: turns_used=%d status=%s evaluator usage=%d/%d"):format(
            final.data.goal.turns_used,
            final.data.goal.status,
            usage.input_tokens,
            usage.output_tokens
        )
    )

    -- Goal turn messages.
    local turns = custom_messages(entries, "pi2_goal_turn")
    check(#turns == 2, "S1 exactly one `pi2_goal_turn` message per goal turn", { count = #turns })
    for index, entry in ipairs(turns) do
        check(type(entry.content) == "string", "S1 the goal turn message is text", { entry = entry })
        check(
            entry.content:find("[pi2-goal] This is an automated goal turn #" .. index, 1, true) == 1,
            "S1 the goal turn message names its turn number",
            { index = index, content = entry.content }
        )
        check(entry.display == true, "S1 the goal turn message is displayed", { entry = entry })
        check(type(entry.details) == "table", "S1 the goal turn message carries details", { entry = entry })
        local detail_keys = {}
        for key in pairs(entry.details) do
            detail_keys[#detail_keys + 1] = key
        end
        table.sort(detail_keys)
        check(
            table.concat(detail_keys, ",") == "goal_id,max_turns,turn",
            "S1 the goal turn details hold only goal_id/max_turns/turn",
            { keys = detail_keys }
        )
        check(entry.details.goal_id == achieved.id, "S1 details.goal_id names the goal", { details = entry.details })
        check(entry.details.turn == index, "S1 details.turn is the turn number", { details = entry.details })
        check(
            entry.details.max_turns == 3 and entry.details.max_turns == achieved.max_turns,
            "S1 details.max_turns carries the goal's configured turn budget",
            { details = entry.details, budget = achieved.max_turns }
        )
        check(entry.content:find("Verify command:", 1, true) ~= nil, "S1 each turn restates the verify command", {
            content = entry.content,
        })
    end
    check(
        turns[2].content:find("Previous independent evaluation (turn 1): continue", 1, true) ~= nil,
        "S1 turn 2 carries the previous evaluation as feedback",
        { content = turns[2].content }
    )
    step("S1 goal turn messages are custom messages with details")

    -- Verify really ran in the session cwd and the goal is achieved.
    check(uv.fs_stat(marker) ~= nil, "S1 --verify ran `test -f goal-marker.txt` successfully in the session cwd", {
        marker = marker,
    })

    -- The wire: one goal turn per automatic continuation, one evaluator per settle.
    local requests = requests_since(start_index)
    for _, req in ipairs(requests) do
        check(req.kind ~= "other", "S1 every provider request is a goal turn or an evaluator call", {
            n = req.n,
            user = req.user:sub(1, 200),
        })
        check(
            req.raw:find("pi2_goal_state", 1, true) == nil and req.raw:find("pi2_goal_digest", 1, true) == nil,
            "S1 goal state entries never reach the model context",
            { n = req.n }
        )
    end
    local goal_requests = requests_of_kind(requests, "goal")
    local turn_one = {}
    local turn_two = {}
    for _, req in ipairs(goal_requests) do
        if req.turn == 1 then
            turn_one[#turn_one + 1] = req
        elseif req.turn == 2 then
            turn_two[#turn_two + 1] = req
        end
    end
    check(#turn_one == 2, "S1 turn 1 costs two requests (tool call + follow-up after the tool result)", {
        count = #turn_one,
    })
    check(#turn_two == 1, "S1 turn 2 costs one request", { count = #turn_two })
    check(turn_one[1].tools > 0, "S1 the agent request declares tools", { tools = turn_one[1].tools })
    check(turn_one[1].last_role == "user", "S1 the first goal request follows the goal turn message", {
        last_role = turn_one[1].last_role,
    })
    check(turn_one[2].last_role == "tool", "S1 the second goal request follows the tool result", {
        last_role = turn_one[2].last_role,
    })
    check(
        turn_two[1].user:find("Previous independent evaluation (turn 1): continue", 1, true) ~= nil,
        "S1 the model sees the previous verdict in turn 2's prompt",
        { user = turn_two[1].user }
    )

    local evaluators = requests_of_kind(requests, "evaluator")
    check(#evaluators == 2, "S1 one evaluator call per settled goal turn", { count = #evaluators })
    for _, req in ipairs(evaluators) do
        check(req.tools == 0, "S1 the evaluator is called with NO tools", { n = req.n, tools = req.tools })
        check(
            req.system:find("independent evaluator", 1, true) ~= nil,
            "S1 the evaluator system prompt marks it independent",
            { n = req.n }
        )
        check(
            req.system:find('"verdict":"done|continue|blocked"', 1, true) ~= nil,
            "S1 the evaluator system prompt carries the JSON verdict schema",
            { n = req.n }
        )
        check(
            type(goal_requests[1].tools) == "number" and goal_requests[1].tools > 0,
            "S1 sanity: tools exist elsewhere"
        )
    end
    check(
        evaluators[1].user:find("Tool calls: 1; tool results: 1.", 1, true) ~= nil,
        "S1 the evaluator sees the turn's tool activity",
        { user = evaluators[1].user }
    )
    check(
        evaluators[1].user:find("toolCall bash", 1, true) ~= nil
            and evaluators[1].user:find("toolResult bash", 1, true) ~= nil,
        "S1 the evaluator's transcript excerpt carries the bash call and result",
        { user = evaluators[1].user }
    )
    check(
        evaluators[2].user:find("- turn 1 [evaluator]: continue", 1, true) ~= nil,
        "S1 the second evaluator call sees the previous verdict",
        { user = evaluators[2].user }
    )
    check(marker_at_evaluator == true, "S1 the tool call really ran before the first evaluation")
    step("S1 wire: 2 goal-turn requests + 1 confirmation + 2 tool-free evaluator calls")

    -- No turn after achieved, and no second user prompt anywhere.
    local requests_before = #provider.requests
    vim.wait(2500, function()
        return false
    end)
    check(#provider.requests == requests_before, "S1 no new model request after `achieved`", {
        before = requests_before,
        after = #provider.requests,
    })
    check(#custom_messages(read_session(session_dir), "pi2_goal_turn") == 2, "S1 no third goal turn is started", {})
    check(prompt_seq == 1, "S1 the loop needed exactly one user prompt", { prompts = prompt_seq })

    check(
        wait_status(backend, "goal achieved 2/3", 10000) ~= nil,
        "S1 the status line reports the achieved goal and its budget",
        { statuses = status_texts(backend) }
    )
    local achieved_notify = wait_notify(backend, "Goal achieved:", 5000)
    check(achieved_notify ~= nil, "S1 the user is notified that the goal was achieved", {})
    step("S1 no further turn after achieved; status/notify reflect it")

    stop_backend(backend)
    return first_session_file(session_dir)
end

-- ---------------------------------------------------------------------------
-- S2: the verify gate
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_verify_gate(agent_dir)
    step("S2 verify gate (done + failing verify -> continue, verify runs only on done)")
    local session_dir = RUN_ROOT .. "/s2/sessions"
    local cwd = RUN_ROOT .. "/s2/cwd"
    vim.fn.mkdir(cwd, "p")
    local log = cwd .. "/verify-runs.log"
    vim.fn.delete(log)
    local goal_file = write_goal_config("s2", { enabled = true })

    local start_index = #provider.requests
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("I consider the work finished.")
        end
        if req.kind == "evaluator" then
            if req.turn == 2 then
                return verdict_response({
                    verdict = "done",
                    reason = "the assistant says the work is finished",
                    evidence = { "assistant text: I consider the work finished" },
                    progress = true,
                })
            end
            return verdict_response({
                verdict = "continue",
                reason = "still working",
                evidence = { "assistant text: I consider the work finished" },
                progress = true,
                next_step = "Keep going.",
            })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model")
    check(pinned ~= nil and pinned.success ~= false, "S2 the fake model is selected", { stderr = backend.stderr })

    local verdict = "echo verified >> " .. log .. "; test -f never-created.txt"
    local res = send_prompt(
        backend,
        "/goal prove the verify gate --done 'never-created.txt exists' --turns 3 --verify '" .. verdict .. "'"
    )
    check(res ~= nil and res.success ~= false, "S2 the /goal command is accepted", { res = res })

    local paused = wait_goal(session_dir, function(goal)
        return goal.status == "paused"
    end, 90000, "S2 budget pause")
    check(paused ~= nil, "S2 the goal pauses at the turn budget", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(paused.paused_reason == "budget_exhausted", "S2 the pause reason is the turn budget", { goal = paused })
    check(paused.turns_used == 3 and paused.max_turns == 3, "S2 the budget pause lands at 3/3", { goal = paused })
    step("S2 budget pause at 3/3")

    local entries = read_session(session_dir)
    local states = custom_entries(entries, "pi2_goal_state")
    for _, entry in ipairs(states) do
        local goal = entry_goal(entry)
        if goal ~= nil then
            check(goal.status ~= "achieved", "S2 a failing verify never settles the goal as achieved", { goal = goal })
        end
    end

    local final = entry_goal(states[#states])
    -- Both verdicts of turn 2 are kept: the evaluator's `done` and the verify-failure
    -- `continue` (`source = "verify"`, `progress = false`).
    local verify_record = final.history[3]
    check(
        final.history[2].verdict == "done" and final.history[2].source == "evaluator",
        "S2 the evaluator's `done` verdict is kept in history",
        { record = final.history[2] }
    )
    check(
        verify_record.verdict == "continue" and verify_record.source == "verify",
        "S2 the done verdict was rewritten to `continue` (source verify)",
        { history = final.history }
    )
    check(
        verify_record.progress == false and verify_record.evaluator_progress == true,
        "S2 the verify record is marked no-progress while the evaluator saw progress",
        { record = verify_record }
    )
    check(
        verify_record.reason:find("verify command failed (exit 1)", 1, true) ~= nil,
        "S2 the rewritten verdict names the verify failure",
        { record = verify_record }
    )
    check(
        #verify_record.evidence > 0 and verify_record.evidence[1] == "(no output)",
        "S2 the verify output tail is the evidence",
        { record = verify_record }
    )
    check(verify_record.next_step == "Make the verification command pass.", "S2 the rewritten verdict sets next_step", {
        record = verify_record,
    })
    local kinds = {}
    for index, record in ipairs(final.history) do
        kinds[#kinds + 1] = string.format("%d:%s", record.turn, record.verdict)
    end
    check(
        table.concat(kinds, ",") == "1:continue,2:done,2:continue,3:continue",
        "S2 the dual-record history keeps the evaluator done and the verify continue",
        {
            kinds = table.concat(kinds, ","),
        }
    )
    check(
        final.last_verdict.verdict == "continue" and final.last_verdict.turn == 3,
        "S2 the last verdict belongs to turn 3",
        { last = final.last_verdict }
    )
    step("S2 done was rewritten to continue and never settled")

    -- verify ran exactly once (only the `done` verdict), in the session cwd.
    local log_content = read_file(log) or ""
    local lines = 0
    for _ in log_content:gmatch("[^\n]+") do
        lines = lines + 1
    end
    check(lines == 1, "S2 verify runs only for a `done` verdict (once in 3 turns)", { log = log_content })
    step("S2 verify ran exactly once for 3 turns")

    -- The failure text reached the next goal turn.
    local requests = requests_since(start_index)
    local turn_three = nil
    for _, req in ipairs(requests_of_kind(requests, "goal")) do
        if req.turn == 3 then
            turn_three = req
        end
    end
    check(turn_three ~= nil, "S2 a third goal turn ran", { requests = #requests })
    check(
        turn_three.user:find("Previous independent evaluation (turn 2): continue", 1, true) ~= nil,
        "S2 turn 3 sees the rewritten verdict as feedback",
        { turn = turn_three.turn }
    )
    check(
        turn_three.user:find("verify command failed (exit 1)", 1, true) ~= nil,
        "S2 the verify failure text is fed into the next goal turn",
        { user = turn_three.user }
    )
    check(
        turn_three.user:find("Make the verification command pass.", 1, true) ~= nil,
        "S2 the rewritten next_step is fed into the next goal turn",
        { user = turn_three.user }
    )
    -- Turn 2 must NOT carry a verify failure (turn 1 was a plain continue).
    for _, req in ipairs(requests_of_kind(requests, "goal")) do
        if req.turn == 2 then
            check(
                req.user:find("verify command failed", 1, true) == nil,
                "S2 a plain `continue` does not invent a verify failure",
                { user = req.user }
            )
        end
    end
    local evaluators = requests_of_kind(requests, "evaluator")
    check(#evaluators == 3, "S2 one evaluator call per settled turn", { count = #evaluators })
    step("S2 the verify failure is fed into the next goal turn")

    check(
        wait_status(backend, "goal paused:budget_exhausted 3/3", 10000) ~= nil,
        "S2 the status line reports the budget pause",
        { statuses = status_texts(backend) }
    )
    local paused_notify = wait_notify(backend, "Goal paused: turn budget exhausted (3/3)", 5000)
    check(paused_notify ~= nil, "S2 the user is notified about the budget pause", {
        notifies = notify_messages(backend),
    })

    stop_backend(backend)
end

-- ---------------------------------------------------------------------------
-- S3: guardrails and /goal commands
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_commands(agent_dir)
    step("S3 guardrails + /goal pause|resume|status|history|clear, default_turns from the runtime JSON")
    local session_dir = RUN_ROOT .. "/s3/sessions"
    local cwd = RUN_ROOT .. "/s3/cwd"
    vim.fn.mkdir(cwd, "p")
    -- `default_turns: 1` proves the extension reads the runtime JSON file, and
    -- `evaluator.model` proves the pinned evaluator resolves through the registry.
    local goal_file = write_goal_config("s3", {
        enabled = true,
        default_turns = 1,
        evaluator = { model = PROVIDER .. "/" .. MODEL_ID },
    })

    local start_index = #provider.requests
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("Working on it.")
        end
        if req.kind == "evaluator" then
            if req.turn == 1 then
                return verdict_response({
                    verdict = "continue",
                    reason = "started but not finished",
                    evidence = { "assistant text: Working on it." },
                    progress = true,
                    next_step = "Finish the work.",
                })
            end
            return verdict_response({
                verdict = "done",
                reason = "the work is finished",
                evidence = { "assistant text: Working on it.", "second turn completed the objective" },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model")
    check(pinned ~= nil and pinned.success ~= false, "S3 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal guardrail probe")
    check(res ~= nil and res.success ~= false, "S3 the /goal command is accepted", { res = res })

    local paused = wait_goal(session_dir, function(goal)
        return goal.status == "paused"
    end, 60000, "S3 budget pause from default_turns")
    check(paused ~= nil, "S3 `default_turns` from the runtime JSON bounds the goal", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(paused.max_turns == 1, "S3 the runtime JSON's default_turns was applied", { goal = paused })
    check(paused.paused_reason == "budget_exhausted", "S3 the budget guardrail paused the goal", { goal = paused })
    check(paused.turns_used == 1, "S3 exactly one turn ran", { goal = paused })
    step("S3 default_turns=1 -> paused(budget_exhausted) after one automated turn")

    check(
        any_contains(notify_messages(backend), "not available") == nil,
        "S3 the pinned evaluator model resolved (no fallback warning)",
        { notifies = notify_messages(backend) }
    )

    -- No auto-continue while paused.
    local requests_before = #provider.requests
    vim.wait(2000, function()
        return false
    end)
    check(#provider.requests == requests_before, "S3 a paused goal starts no turn", {
        before = requests_before,
        after = #provider.requests,
    })

    local since = #backend.events
    run_goal_command(backend, "pause")
    local already = wait_notify(backend, "Goal is already paused (budget_exhausted)", 10000, since)
    check(already ~= nil, "S3 `/goal pause` reports the existing pause", {
        notifies = notify_messages(backend),
    })

    since = #backend.events
    run_goal_command(backend, "resume")
    local refused = wait_notify(backend, "turn budget exhausted (1/1)", 10000, since)
    check(refused ~= nil, "S3 `/goal resume` refuses while the turn budget is exhausted", {
        notifies = notify_messages(backend),
    })
    check(
        refused.message:find("use /goal edit --turns N", 1, true) ~= nil,
        "S3 the refusal explains how to raise the budget",
        { message = refused.message }
    )
    step("S3 pause/resume notifications behave")

    since = #backend.events
    run_goal_command(backend, "status")
    local status_notify = wait_notify(backend, "Status: paused (budget_exhausted)", 10000, since)
    check(status_notify ~= nil, "S3 `/goal status` reports the paused state", {
        notifies = notify_messages(backend),
    })
    for _, needle in ipairs({
        "Objective: guardrail probe",
        "Turns used: 1/1",
        "Last verdict: #1 continue",
        "Evaluator usage: input=",
        "evidence: assistant text: Working on it.",
    }) do
        check(
            status_notify.message:find(needle, 1, true) ~= nil,
            "S3 `/goal status` includes `" .. needle .. "`",
            { message = status_notify.message }
        )
    end
    step("S3 `/goal status` notification carries the full summary")

    since = #backend.events
    run_goal_command(backend, "history")
    local history_notify = wait_notify(backend, "#1 continue", 10000, since)
    check(history_notify ~= nil, "S3 `/goal history` lists the verdict", { notifies = notify_messages(backend) })
    check(
        history_notify.message:find("progress=true", 1, true) ~= nil,
        "S3 the history line carries the progress flag",
        { message = history_notify.message }
    )

    -- Raise the budget through the internal patch command the UI uses.
    since = #backend.events
    run_goal_command(backend, "__update " .. b64url(vim.json.encode({ turns = 3 })))
    local updated = wait_notify(backend, "Goal updated.", 10000, since)
    check(updated ~= nil, "S3 the internal update command patches the goal", {
        notifies = notify_messages(backend),
    })
    local patched = wait_goal(session_dir, function(goal)
        return goal.max_turns == 3
    end, 10000, "S3 patched max_turns")
    check(patched ~= nil, "S3 the patched budget is persisted", {})
    check(patched.status == "paused", "S3 patching the budget does not silently resume", { goal = patched })
    step("S3 __update raised the budget to 3")

    since = #backend.events
    run_goal_command(backend, "resume")
    local resumed = wait_notify(backend, "Goal resumed.", 10000, since)
    check(resumed ~= nil, "S3 `/goal resume` resumes the paused goal", { notifies = notify_messages(backend) })
    local achieved = wait_goal(session_dir, function(goal)
        return goal.status == "achieved"
    end, 60000, "S3 resumed goal achieved")
    check(achieved ~= nil, "S3 resuming starts goal turn 2 automatically and it reaches achieved", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(achieved.turns_used == 2, "S3 the resumed run used turn 2", { goal = achieved })
    check(
        wait_status(backend, "goal achieved 2/3", 10000) ~= nil,
        "S3 the status line follows the resumed run",
        { statuses = status_texts(backend) }
    )
    step("S3 resume continued the loop without another prompt")

    since = #backend.events
    run_goal_command(backend, "pause")
    local achieved_pause = wait_notify(backend, "Goal is already achieved.", 10000, since)
    check(achieved_pause ~= nil, "S3 an achieved goal cannot be paused", { notifies = notify_messages(backend) })

    since = #backend.events
    run_goal_command(backend, "history")
    local achieved_history = wait_notify(backend, "#2 done", 10000, since)
    check(achieved_history ~= nil, "S3 the history now ends with the done verdict", {
        notifies = notify_messages(backend),
    })

    -- `/goal clear` asks for confirmation over the RPC UI channel, and the
    -- command's own response is only emitted once the dialog is answered.
    since = #backend.events
    local clear_id = send_goal_command_async(backend, "clear")
    local confirm = wait_event(backend, function(ev)
        return ev.type == "extension_ui_request" and ev.method == "confirm" and ev._n > since
    end, 15000, "clear confirm")
    check(confirm ~= nil, "S3 `/goal clear` asks for confirmation", { stderr = backend.stderr })
    check(
        type(confirm.title) == "string" and confirm.title:find("Clear", 1, true) ~= nil,
        "S3 the confirmation names the action",
        { request = confirm }
    )
    send(backend, { type = "extension_ui_response", id = confirm.id, confirmed = true })
    local clear_res = wait_event(backend, function(ev)
        return ev.type == "response" and ev.command == "prompt" and ev.id == clear_id
    end, 15000, "clear prompt response")
    check(
        clear_res ~= nil
            and clear_res.success ~= false
            and type(clear_res.data) == "table"
            and clear_res.data.disposition == "handled",
        "S3 the confirmed clear is handled",
        { res = clear_res }
    )
    local cleared = wait_notify(backend, "Goal cleared.", 10000, since)
    check(cleared ~= nil, "S3 a confirmed clear reports success", { notifies = notify_messages(backend) })
    local states = custom_entries(read_session(session_dir), "pi2_goal_state")
    check(#states > 0 and is_null(states[#states].data.goal), "S3 the cleared goal is persisted as null", {
        last = states[#states] and states[#states].data,
    })
    step("S3 confirmed clear -> goal null")

    since = #backend.events
    run_goal_command(backend, "status")
    local empty = wait_notify(backend, "No goal in this session.", 10000, since)
    check(empty ~= nil, "S3 status reports the empty session after clear", { notifies = notify_messages(backend) })

    -- The evaluator model pin resolved: the wire names the resolved model and
    -- no fallback warning was emitted (checked above).
    local evaluators = requests_of_kind(requests_since(start_index), "evaluator")
    check(#evaluators == 2, "S3 one evaluator call per settled turn", { count = #evaluators })
    for _, req in ipairs(evaluators) do
        check(req.tools == 0, "S3 the evaluator still gets no tools", { n = req.n })
        check(req.body.model == MODEL_ID, "S3 the pinned evaluator model is the session fake model", {
            model = req.body.model,
        })
    end

    stop_backend(backend)
end

-- ---------------------------------------------------------------------------
-- S4: recovery digest from an ACTIVE goal
-- ---------------------------------------------------------------------------

---@param agent_dir string
---@param source_file string a session file from S1
local function scenario_recovery(agent_dir, source_file)
    step("S4 resume a session with an ACTIVE goal -> digest paused(recovered)")
    check(type(source_file) == "string" and uv.fs_stat(source_file) ~= nil, "S4 S1's session file exists", {
        source = source_file,
    })
    -- Truncate the transcript right after the first `pi2_goal_state` entry that
    -- holds an ACTIVE goal: a session that was closed mid-loop.
    local objective = nil
    local goal_id = nil
    local recovered_dir = RUN_ROOT .. "/s4/sessions"
    local recovered_cwd = RUN_ROOT .. "/s4/cwd"
    vim.fn.mkdir(recovered_dir, "p")
    vim.fn.mkdir(recovered_cwd, "p")
    local copy = recovered_dir .. "/" .. vim.fn.fnamemodify(source_file, ":t")
    truncate_session_at(source_file, copy, function(entry)
        if entry.type ~= "custom" or entry.customType ~= "pi2_goal_state" then
            return false
        end
        local goal = entry_goal(entry)
        if goal == nil or goal.status ~= "active" then
            return false
        end
        objective = goal.objective
        goal_id = goal.id
        return true
    end, "S4 S1's transcript holds an active goal state to truncate at")

    local goal_file = write_goal_config("s4", { enabled = true })
    local requests_before = #provider.requests
    provider.script = function(req)
        return text_response("no turn should have started")
    end
    local backend = start_backend({
        session_dir = recovered_dir .. "/live",
        cwd = recovered_cwd,
        goal_file = goal_file,
        agent_dir = agent_dir,
    })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (recovery)")
    check(pinned ~= nil and pinned.success ~= false, "S4 the fake model is selected", { stderr = backend.stderr })

    local since = switch_session(backend, copy, "S4 the truncated session is resumed")

    local digest_event = wait_event(backend, function(ev)
        if ev.type ~= "entry_appended" or ev._n <= since then
            return false
        end
        local entry = ev.entry
        return type(entry) == "table" and entry.type == "custom" and entry.customType == "pi2_goal_digest"
    end, 30000, "recovery digest")
    check(digest_event ~= nil, "S4 resuming re-emits `pi2_goal_digest`", { stderr = backend.stderr })
    local digest_goal = entry_goal(digest_event.entry)
    check(digest_goal ~= nil, "S4 the digest carries the folded goal", { data = digest_event.entry.data })
    check(digest_goal.status == "paused", "S4 an active goal is recovered as paused", { goal = digest_goal })
    check(digest_goal.paused_reason == "recovered", "S4 the recovery reason is `recovered`", { goal = digest_goal })
    check(digest_goal.id == goal_id, "S4 the digest keeps the goal id", { goal = digest_goal, expected = goal_id })
    check(digest_goal.objective == objective, "S4 the digest keeps the objective", { goal = digest_goal })
    step("S4 digest: paused(recovered)")

    vim.wait(2500, function()
        return false
    end)
    check(#provider.requests == requests_before, "S4 a recovered goal starts no turn", {
        before = requests_before,
        after = #provider.requests,
    })

    seq = seq + 1
    local entries_res =
        request(backend, { id = ("entries-%d"):format(seq), type = "get_entries" }, "get_entries", 30000, "get_entries")
    check(entries_res ~= nil and entries_res.success ~= false, "S4 get_entries responded", { res = entries_res })
    local last = nil
    for _, entry in ipairs(entries_res.data.entries or {}) do
        if entry.type == "custom" and entry.customType == "pi2_goal_digest" then
            last = entry
        end
    end
    check(last ~= nil and entry_goal(last).paused_reason == "recovered", "S4 the digest is an appended custom entry", {
        entry = last,
    })
    stop_backend(backend)
end

-- ---------------------------------------------------------------------------
-- S5: enabled = false
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_disabled(agent_dir)
    step("S5 enabled=false in the runtime JSON -> the extension registers nothing")
    local session_dir = RUN_ROOT .. "/s5/sessions"
    local cwd = RUN_ROOT .. "/s5/cwd"
    vim.fn.mkdir(cwd, "p")
    local goal_file = write_goal_config("s5", { enabled = false })
    local requests_before = #provider.requests
    provider.script = function()
        return text_response("no goal turn should have started")
    end
    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local commands = get_commands(backend)
    check(
        commands.goal ~= nil,
        "S5 a disabled goal extension still registers `/goal` so it can explain itself",
        { commands = commands }
    )
    local since = #backend.events
    run_goal_command(backend, "status")
    check(
        wait_notify(backend, "Goal extension is disabled", 10000, since) ~= nil,
        "S5 /goal reports the disabled extension instead of running silently",
        { notifies = notify_messages(backend) }
    )
    vim.wait(1500, function()
        return false
    end)
    local entries = read_session(session_dir)
    check(#custom_entries(entries, "pi2_goal_digest") == 0, "S5 a disabled extension emits no digest", {})
    check(#custom_entries(entries, "pi2_goal_state") == 0, "S5 a disabled extension persists no state", {})
    check(#provider.requests == requests_before, "S5 a disabled extension starts no turn", {})
    stop_backend(backend)
    step("S5 disabled: /goal explains it, no digest/state/turn")
end

-- ---------------------------------------------------------------------------
-- S6: a goal-only session gets an auto title
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_goal_title(agent_dir)
    step("S6 goal-only session -> title.ts drafts a title from the goal objective")
    local session_dir = RUN_ROOT .. "/s6/sessions"
    local cwd = RUN_ROOT .. "/s6/cwd"
    vim.fn.mkdir(cwd, "p")
    local title_file = write_title_config("s6", {
        enabled = true,
        model = PROVIDER .. "/" .. MODEL_ID,
        refine = false,
        avoidSiblings = 0,
    })
    local goal_file = write_goal_config("s6", { enabled = true })
    local objective = "我在测试 goal 功能"
    local title = "测试 goal 功能"
    local start_index = #provider.requests
    provider.script = function(req)
        if req.kind == "title" then
            return text_response(title)
        end
        if req.kind == "goal" then
            return text_response("Goal objective handled in one turn.")
        end
        if req.kind == "evaluator" then
            return verdict_response({
                verdict = "done",
                reason = "the goal turn completed the objective",
                evidence = { "assistant text: Goal objective handled in one turn." },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend = start_backend({
        session_dir = session_dir,
        cwd = cwd,
        goal_file = goal_file,
        title_file = title_file,
        extra_extensions = { PLUGIN_ROOT .. "/extensions/title.ts" },
        agent_dir = agent_dir,
    })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (title)")
    check(pinned ~= nil and pinned.success ~= false, "S6 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal " .. objective .. " --turns 2")
    check(res ~= nil and res.success ~= false, "S6 the /goal command is accepted", {
        res = res,
        stderr = backend.stderr,
    })
    check(res.data and res.data.disposition == "handled", "S6 /goal is handled", { res = res })

    local achieved = wait_goal(session_dir, function(goal)
        return goal.status == "achieved"
    end, 60000, "S6 goal achieved")
    check(achieved ~= nil, "S6 the goal reaches achieved", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })

    -- Title generation is fire-and-forget after turn_end: poll for its entry.
    local title_entry = nil
    local session_file = nil
    local entries = {}
    vim.wait(15000, function()
        session_file = first_session_file(session_dir)
        entries = read_session(session_dir)
        local titles = custom_entries(entries, "pi2_title")
        title_entry = titles[#titles]
        return title_entry ~= nil
    end, 50)
    check(title_entry ~= nil and session_file ~= nil, "S6 title.ts records a pi2_title entry", {
        session_file = session_file,
        notifies = notify_messages(backend),
    })
    check(title_entry.data.source == "auto", "S6 the title entry is marked auto", { data = title_entry.data })
    check(title_entry.data.phase == "first", "S6 the title entry is the first phase", { data = title_entry.data })
    check(title_entry.data.name == title, "S6 the title entry stores the fake title", { data = title_entry.data })
    step("S6 pi2_title: source=auto phase=first name=" .. title)

    -- The fallback only applies because this session has no user message.
    check(#custom_messages(entries, "pi2_goal_turn") == 1, "S6 one goal turn custom message ran", {
        count = #custom_messages(entries, "pi2_goal_turn"),
    })
    for _, entry in ipairs(entries) do
        local role = entry.role
        if role == nil and type(entry.message) == "table" then
            role = entry.message.role
        end
        check(role ~= "user", 'S6 the session JSONL contains no role:"user" message', { entry = entry })
    end
    check(
        (read_file(session_file) or ""):find('"role":"user"', 1, true) == nil,
        'S6 the raw session JSONL contains no role:"user" message',
        { session_file = session_file }
    )
    step('S6 transcript: no role:"user" message (goalObjectiveBasis fallback)')

    -- pi persisted the name and reported the change over RPC.
    local session_info = nil
    for _, entry in ipairs(entries) do
        if entry.type == "session_info" then
            session_info = entry
        end
    end
    check(session_info ~= nil, "S6 pi persists a session_info entry", { session_file = session_file })
    check(session_info.name == title, "S6 session_info carries the generated name", { session_info = session_info })
    local info_event = nil
    for _, ev in ipairs(backend.events) do
        if ev.type == "session_info_changed" and ev.name == title then
            info_event = ev
        end
    end
    check(info_event ~= nil, "S6 pi emits session_info_changed with the generated name", {
        events = #backend.events,
    })
    step("S6 name persisted: session_info entry + session_info_changed RPC event")

    -- The wire: exactly one title request, carrying the objective, no tools.
    vim.wait(1000, function()
        return false
    end)
    local requests = requests_since(start_index)
    local title_requests = requests_of_kind(requests, "title")
    check(#title_requests == 1, "S6 exactly one title request is issued", {
        count = #title_requests,
        kinds = vim.tbl_map(function(req)
            return req.kind
        end, requests),
    })
    local title_req = title_requests[1]
    check(
        title_req.raw:find(objective, 1, true) ~= nil,
        "S6 the title request body carries the goal objective",
        { user = title_req.user }
    )
    check(
        title_req.tools == 0 and is_null(title_req.body.tools),
        "S6 the title request carries no tools",
        { tools = title_req.tools, body_tools = title_req.body.tools }
    )
    check(title_req.body.model == MODEL_ID, "S6 the pinned title model is the fake model", {
        model = title_req.body.model,
    })
    check(#requests_of_kind(requests, "goal") == 1, "S6 one goal request ran", {
        count = #requests_of_kind(requests, "goal"),
    })
    check(#requests_of_kind(requests, "evaluator") == 1, "S6 one evaluator request ran", {
        count = #requests_of_kind(requests, "evaluator"),
    })
    step("S6 wire: 1 title request with objective text and no tools")

    stop_backend(backend)
end

-- ---------------------------------------------------------------------------
-- S7: the digest rule
-- ---------------------------------------------------------------------------

---@param agent_dir string
---@param achieved_source string S1's session file (holds an ACHIEVED goal)
local function scenario_digest_rule(agent_dir, achieved_source)
    step("S7 digest rule: one {goal:null} startup digest, none on resume, achieved re-emits")
    local session_dir = RUN_ROOT .. "/s7/sessions"
    local cwd = RUN_ROOT .. "/s7/cwd"
    vim.fn.mkdir(cwd, "p")
    local goal_file = write_goal_config("s7", { enabled = true })
    local requests_before = #provider.requests
    provider.script = function(req)
        if req.kind == "goal" or req.kind == "evaluator" or req.kind == "title" then
            return text_response("no goal turn should have started")
        end
        return text_response("plain reply")
    end
    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local first_pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (goal-less)")
    check(
        first_pinned ~= nil and first_pinned.success ~= false,
        "S7 the fake model is selected for the goal-less session",
        { stderr = backend.stderr }
    )
    -- A plain prompt creates the session file (no `/goal` involved).
    local prompt_res = send_prompt(backend, "say hello")
    check(prompt_res ~= nil and prompt_res.success ~= false, "S7 the goal-less prompt is accepted", {
        res = prompt_res,
        stderr = backend.stderr,
    })
    local goal_less_settled = wait_event(backend, function(ev)
        return ev.type == "agent_settled"
    end, 30000, "S7 goal-less turn settled")
    check(goal_less_settled ~= nil, "S7 the goal-less turn settles", { stderr = backend.stderr })

    local source_file = nil
    local startup_digests = {}
    vim.wait(10000, function()
        source_file = first_session_file(session_dir)
        if source_file == nil then
            return false
        end
        startup_digests = custom_entries(read_session(session_dir), "pi2_goal_digest")
        return #startup_digests >= 1
    end, 50)
    check(source_file ~= nil and #startup_digests == 1, "S7 a goal-less session writes exactly one startup digest", {
        source = source_file,
        count = #startup_digests,
        stderr = backend.stderr,
    })
    check(is_null(startup_digests[1].data.goal), "S7 the startup digest stores goal:null", {
        data = startup_digests[1].data,
    })
    check(startup_digests[1].data.v == 1, "S7 the startup digest is versioned", { data = startup_digests[1].data })
    check(
        #custom_entries(read_session(session_dir), "pi2_goal_state") == 0,
        "S7 a goal-less session writes no state entry",
        {}
    )
    check(#provider.requests == requests_before + 1, "S7 the goal-less prompt made one model request", {
        before = requests_before,
        after = #provider.requests,
    })
    local requests_after_prompt = #provider.requests
    stop_backend(backend)
    step("S7 startup: one {goal:null} digest")

    -- Resume that same session in a fresh process: the newest digest already
    -- says {goal:null}, so no further digest may be appended.
    local resume_dir = RUN_ROOT .. "/s7/resume/sessions"
    local resume_cwd = RUN_ROOT .. "/s7/resume/cwd"
    vim.fn.mkdir(resume_cwd, "p")
    local backend2 =
        start_backend({ session_dir = resume_dir, cwd = resume_cwd, goal_file = goal_file, agent_dir = agent_dir })
    local startup_event = wait_event(backend2, function(ev)
        return ev.type == "entry_appended"
            and type(ev.entry) == "table"
            and ev.entry.type == "custom"
            and ev.entry.customType == "pi2_goal_digest"
    end, 10000, "S7 resume process startup digest")
    check(startup_event ~= nil, "S7 the resume process started with the goal extension enabled", {
        stderr = backend2.stderr,
    })
    local since = switch_session(backend2, source_file, "S7 the goal-less session is resumed")
    vim.wait(1500, function()
        return false
    end)
    local resumed_digests = custom_entries(read_session(session_dir), "pi2_goal_digest")
    check(#resumed_digests == 1, "S7 resuming a goal-less session emits no further digest (count stays 1)", {
        count = #resumed_digests,
    })
    check(is_null(resumed_digests[1].data.goal), "S7 the sole digest still stores goal:null", {
        data = resumed_digests[1].data,
    })
    for _, ev in ipairs(backend2.events) do
        local is_digest = ev._n > since
            and ev.type == "entry_appended"
            and type(ev.entry) == "table"
            and ev.entry.type == "custom"
            and ev.entry.customType == "pi2_goal_digest"
        check(not is_digest, "S7 resuming a goal-less session emits no digest event", { event = ev })
    end
    check(#provider.requests == requests_after_prompt, "S7 resuming a goal-less session starts no turn", {})
    stop_backend(backend2)
    step("S7 goal-less resume: digest count stays 1, no digest event")

    -- An ACHIEVED goal is not null, so resume still writes a digest carrying it.
    check(type(achieved_source) == "string" and uv.fs_stat(achieved_source) ~= nil, "S7 S1's session file exists", {
        source = achieved_source,
    })
    local achieved_root = RUN_ROOT .. "/s7/achieved"
    local achieved_live = achieved_root .. "/live"
    local achieved_cwd = achieved_root .. "/cwd"
    vim.fn.mkdir(achieved_live, "p")
    vim.fn.mkdir(achieved_cwd, "p")
    local copy = achieved_root .. "/" .. vim.fn.fnamemodify(achieved_source, ":t")
    local achieved_goal = nil
    truncate_session_at(achieved_source, copy, function(entry)
        if entry.type ~= "custom" or entry.customType ~= "pi2_goal_state" then
            return false
        end
        local goal = entry_goal(entry)
        if goal == nil or goal.status ~= "achieved" then
            return false
        end
        achieved_goal = goal
        return true
    end, "S7 S1's transcript holds an ACHIEVED goal state to truncate at")
    check(achieved_goal ~= nil, "S7 the truncated state holds an achieved goal", {})

    local backend3 = start_backend({
        session_dir = achieved_live,
        cwd = achieved_cwd,
        goal_file = goal_file,
        agent_dir = agent_dir,
    })
    local pinned = pin_model(backend3, PROVIDER, MODEL_ID, "set_model (achieved resume)")
    check(pinned ~= nil and pinned.success ~= false, "S7 the fake model is selected", { stderr = backend3.stderr })
    local achieved_since = switch_session(backend3, copy, "S7 the achieved session is resumed")
    local digest_event = wait_event(backend3, function(ev)
        if ev.type ~= "entry_appended" or ev._n <= achieved_since then
            return false
        end
        local entry = ev.entry
        return type(entry) == "table" and entry.type == "custom" and entry.customType == "pi2_goal_digest"
    end, 30000, "S7 achieved digest")
    check(digest_event ~= nil, "S7 resuming an ACHIEVED goal emits a digest", { stderr = backend3.stderr })
    local digest_goal = entry_goal(digest_event.entry)
    check(digest_goal ~= nil, "S7 the digest carries the achieved goal", { data = digest_event.entry.data })
    check(digest_goal.status == "achieved", "S7 the emitted digest keeps the achieved status", { goal = digest_goal })
    check(digest_goal.id == achieved_goal.id, "S7 the digest keeps the achieved goal id", {
        goal = digest_goal,
        expected = achieved_goal.id,
    })
    check(digest_goal.objective == achieved_goal.objective, "S7 the digest keeps the achieved objective", {
        goal = digest_goal,
        expected = achieved_goal.objective,
    })
    local achieved_digests = custom_entries(read_session(achieved_root), "pi2_goal_digest")
    local last_digest = achieved_digests[#achieved_digests]
    check(
        last_digest ~= nil and entry_goal(last_digest) ~= nil and entry_goal(last_digest).status == "achieved",
        "S7 the achieved digest is persisted in the session JSONL",
        { count = #achieved_digests }
    )
    vim.wait(1000, function()
        return false
    end)
    check(#provider.requests == requests_after_prompt, "S7 no goal turn runs on any resume", {
        before = requests_after_prompt,
        after = #provider.requests,
    })
    stop_backend(backend3)
    step("S7 achieved resume: digest emitted carrying the achieved goal")
end

-- ---------------------------------------------------------------------------
-- S8: `/tree` branch switch back to a pre-goal leaf emits a digest
-- ---------------------------------------------------------------------------

---@param entries table[]
---@param leaf_id string?
---@return table[] branch from root to leaf
local function active_branch(entries, leaf_id)
    local by_id = {}
    for _, entry in ipairs(entries) do
        if type(entry.id) == "string" then
            by_id[entry.id] = entry
        end
    end
    local reversed = {}
    local seen = {}
    local id = leaf_id
    while type(id) == "string" and by_id[id] ~= nil and not seen[id] do
        seen[id] = true
        reversed[#reversed + 1] = by_id[id]
        id = by_id[id].parentId
    end
    local branch = {}
    for index = #reversed, 1, -1 do
        branch[#branch + 1] = reversed[index]
    end
    return branch
end

---@param branch table[]
---@return table? goal
local function fold_goal_branch(branch)
    local current = nil
    for _, entry in ipairs(branch) do
        if
            entry.type == "custom" and (entry.customType == "pi2_goal_state" or entry.customType == "pi2_goal_digest")
        then
            local data = entry.data
            if type(data) == "table" and data.v == 1 then
                if is_null(data.goal) then
                    current = nil
                else
                    current = data.goal
                end
            end
        end
    end
    return current
end

---@param backend GoalE2EBackend
---@param what string
---@return table data
local function get_entries_rpc(backend, what)
    seq = seq + 1
    local res = request(backend, {
        id = ("entries-%d"):format(seq),
        type = "get_entries",
    }, "get_entries", 30000, what)
    check(res ~= nil and res.success ~= false and type(res.data) == "table", what, {
        res = res,
        stderr = backend.stderr,
    })
    return res.data
end

---@param agent_dir string
---@param achieved_source string S1's session file (holds an ACHIEVED goal)
local function scenario_branch_switch(agent_dir, achieved_source)
    step("S8 /tree branch switch back to a pre-goal leaf emits a {goal:null} digest")
    check(type(achieved_source) == "string" and uv.fs_stat(achieved_source) ~= nil, "S8 S1's session file exists", {
        source = achieved_source,
    })
    local switch_root = RUN_ROOT .. "/s8"
    local live_dir = switch_root .. "/live"
    local copy_dir = switch_root .. "/copy"
    local cwd = switch_root .. "/cwd"
    vim.fn.mkdir(live_dir, "p")
    vim.fn.mkdir(copy_dir, "p")
    vim.fn.mkdir(cwd, "p")
    local copy = copy_dir .. "/" .. vim.fn.fnamemodify(achieved_source, ":t")
    write_file(copy, read_file(achieved_source) or "")
    local goal_file = write_goal_config("s8", { enabled = true })
    local requests_before = #provider.requests
    provider.script = function()
        return text_response("no goal turn should have started")
    end
    local backend = start_backend({
        session_dir = live_dir,
        cwd = cwd,
        goal_file = goal_file,
        extra_extensions = { PLUGIN_ROOT .. "/extensions/tree.ts" },
        agent_dir = agent_dir,
    })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (tree branch switch)")
    check(pinned ~= nil and pinned.success ~= false, "S8 the fake model is selected", { stderr = backend.stderr })
    local since_resume = switch_session(backend, copy, "S8 the settled achieved session is resumed")
    local resume_digest_event = wait_event(backend, function(ev)
        if ev.type ~= "entry_appended" or ev._n <= since_resume then
            return false
        end
        local entry = ev.entry
        return type(entry) == "table" and entry.type == "custom" and entry.customType == "pi2_goal_digest"
    end, 30000, "S8 resumed achieved digest")
    check(resume_digest_event ~= nil, "S8 resume emits the achieved digest", { stderr = backend.stderr })
    local resumed_goal = entry_goal(resume_digest_event.entry)
    check(
        resumed_goal ~= nil and resumed_goal.status == "achieved",
        "S8 the session resumes with its achieved goal",
        { data = resume_digest_event.entry.data }
    )

    local before = get_entries_rpc(backend, "S8 get_entries before tree switch")
    local before_entries = before.entries or {}
    local before_digests_all = custom_entries(before_entries, "pi2_goal_digest")
    local before_branch = active_branch(before_entries, before.leafId)
    local before_branch_digests = custom_entries(before_branch, "pi2_goal_digest")
    local before_goal = fold_goal_branch(before_branch)
    check(#before_digests_all > 0, "S8 the session already has digests before the branch switch", {
        count = #before_digests_all,
    })
    check(
        before_goal ~= nil and before_goal.status == "achieved",
        "S8 the active branch before the switch folds to the achieved goal",
        { goal = before_goal }
    )

    local first_goal_index = nil
    for index, entry in ipairs(before_entries) do
        if entry.type == "custom" and entry.customType == "pi2_goal_state" and entry_goal(entry) ~= nil then
            first_goal_index = index
            break
        end
    end
    check(
        first_goal_index ~= nil and first_goal_index > 1,
        "S8 the transcript has an entry before the goal was created",
        { first_goal_index = first_goal_index }
    )
    local pre_goal_id = before_entries[first_goal_index - 1].id
    check(
        type(pre_goal_id) == "string" and pre_goal_id ~= before.leafId,
        "S8 the pre-goal entry is not the current leaf",
        { pre_goal_id = pre_goal_id, leaf = before.leafId }
    )
    local target_branch = active_branch(before_entries, pre_goal_id)
    local target_branch_digests = custom_entries(target_branch, "pi2_goal_digest")
    check(#target_branch_digests > 0, "S8 the pre-goal branch carries a digest", {
        count = #target_branch_digests,
    })
    local target_newest_digest = target_branch_digests[#target_branch_digests]
    check(
        is_null(target_newest_digest.data.goal),
        "S8 the pre-goal branch's newest digest is already {goal:null}",
        { data = target_newest_digest.data }
    )
    check(fold_goal_branch(target_branch) == nil, "S8 the pre-goal branch folds to no goal", {})
    local before_digest_ids = {}
    for _, entry in ipairs(before_digests_all) do
        before_digest_ids[entry.id] = true
    end

    -- Same command shape as lua/pi/tree.lua `M.build_command(id, "none")`:
    -- the tree.ts bridge forwards it to ctx.navigateTree(id, {summarize:false}).
    local tree_command = "/tree " .. pre_goal_id .. " none"
    local switch_since = #backend.events
    local tree_res = send_prompt(backend, tree_command)
    check(
        tree_res ~= nil
            and tree_res.success ~= false
            and type(tree_res.data) == "table"
            and tree_res.data.disposition == "handled",
        "S8 the /tree bridge command is handled",
        { res = tree_res, command = tree_command, stderr = backend.stderr }
    )
    local fresh_digest_event = wait_event(backend, function(ev)
        if ev.type ~= "entry_appended" or ev._n <= switch_since then
            return false
        end
        local entry = ev.entry
        return type(entry) == "table" and entry.type == "custom" and entry.customType == "pi2_goal_digest"
    end, 30000, "S8 branch-switch digest")
    check(
        fresh_digest_event ~= nil,
        "S8 the /tree branch switch appends a fresh pi2_goal_digest",
        { stderr = backend.stderr, notifies = notify_messages(backend) }
    )
    local fresh_entry = fresh_digest_event.entry
    check(is_null(fresh_entry.data.goal), "S8 the branch-switch digest stores goal:null", {
        data = fresh_entry.data,
    })
    check(before_digest_ids[fresh_entry.id] == nil, "S8 the branch-switch digest is a fresh entry", {
        id = fresh_entry.id,
    })

    local after = get_entries_rpc(backend, "S8 get_entries after tree switch")
    local after_entries = after.entries or {}
    local after_digests_all = custom_entries(after_entries, "pi2_goal_digest")
    local after_branch = active_branch(after_entries, after.leafId)
    local after_branch_digests = custom_entries(after_branch, "pi2_goal_digest")
    local after_newest_digest = after_branch_digests[#after_branch_digests]
    check(
        after_newest_digest ~= nil and after_newest_digest.id == fresh_entry.id,
        "S8 the fresh digest is the active branch's newest digest",
        {
            leaf = after.leafId,
            newest = after_newest_digest and after_newest_digest.id,
            fresh = fresh_entry.id,
        }
    )
    check(
        #after_digests_all == #before_digests_all + 1,
        "S8 exactly one digest was appended by the branch switch",
        { before = #before_digests_all, after = #after_digests_all }
    )
    check(fold_goal_branch(after_branch) == nil, "S8 the active branch folds to no goal after the switch", {
        goal = fold_goal_branch(after_branch),
    })
    check(#custom_entries(after_branch, "pi2_goal_state") == 0, "S8 no goal state remains on the active branch", {
        count = #custom_entries(after_branch, "pi2_goal_state"),
    })

    local since_status = #backend.events
    run_goal_command(backend, "status")
    local empty = wait_notify(backend, "No goal in this session.", 10000, since_status)
    check(empty ~= nil, "S8 the extension's folded goal state is null after the branch switch", {
        notifies = notify_messages(backend),
    })
    vim.wait(500, function()
        return false
    end)
    check(#provider.requests == requests_before, "S8 the branch switch starts no model turn", {
        before = requests_before,
        after = #provider.requests,
    })
    stop_backend(backend)
    step(
        ("S8 branch switch: digests total %d -> %d, active-branch %d -> %d, newest goal=null"):format(
            #before_digests_all,
            #after_digests_all,
            #before_branch_digests,
            #after_branch_digests
        )
    )
end

-- ---------------------------------------------------------------------------
-- S9: a verbose but green verify command still achieves the goal
-- ---------------------------------------------------------------------------
-- Regression: `verify_max_output_bytes` used to be passed to `pi.exec` as
-- `maxBuffer`, and pi TERMINATES a command whose output exceeds that buffer
-- (`truncated: true`, `killed: true`, nonzero `code`). A green test runner
-- prints far more than the default 8 KiB, so a realistic `--verify "npm test"`
-- was judged as a failure on every turn and the goal burned its whole turn
-- budget. The cap must only bound the tail we keep and feed back.

---@param agent_dir string
local function scenario_verify_output_cap(agent_dir)
    step("S9 verify printing more than verify_max_output_bytes still achieves (exit 0 wins)")
    local session_dir = RUN_ROOT .. "/s9/sessions"
    local cwd = RUN_ROOT .. "/s9/cwd"
    vim.fn.mkdir(cwd, "p")
    local goal_file = write_goal_config("s9", { enabled = true })

    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("The suites ran green; the log is long but the command exited 0.")
        end
        if req.kind == "evaluator" then
            return verdict_response({
                verdict = "done",
                reason = "the turn reported the suite finished with exit code 0",
                evidence = { "assistant reported the verification command exited 0" },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend = start_backend({
        session_dir = session_dir,
        cwd = cwd,
        goal_file = goal_file,
        agent_dir = agent_dir,
    })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S9)")
    check(pinned ~= nil and pinned.success ~= false, "S9 the fake model is selected", { stderr = backend.stderr })

    -- 20 000 bytes on stdout (2.4x the default 8 192-byte cap), exit 0.
    local verify = "yes x | head -c 20000"
    local res = send_prompt(
        backend,
        "/goal make the noisy suite pass --done 'the suite exits 0' --turns 3 --verify '" .. verify .. "'"
    )
    check(
        res ~= nil and res.success ~= false,
        "S9 the /goal command is accepted",
        { res = res, stderr = backend.stderr }
    )

    local terminal = wait_goal(session_dir, function(goal)
        return goal.status ~= "active"
    end, 90000, "S9 terminal goal state")
    check(terminal ~= nil, "S9 the goal leaves `active`", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(
        terminal.status == "achieved",
        "S9 a green verify that prints more than verify_max_output_bytes still achieves the goal",
        {
            status = terminal.status,
            paused_reason = terminal.paused_reason,
            history = terminal.history,
            notifies = notify_messages(backend),
        }
    )
    check(terminal.verify == verify, "S9 the stored verify command is the noisy one", { verify = terminal.verify })
    check(
        terminal.turns_used == 1,
        "S9 the verbose verify does not force a second goal turn",
        { turns_used = terminal.turns_used }
    )
    local history = terminal.history or {}
    check(
        #history == 1 and history[1].verdict == "done",
        "S9 the evaluator's `done` is not rewritten to `continue` by the verify gate",
        { history = history }
    )
    stop_backend(backend)
    step("S9 verbose verify: achieved on turn 1, verdict stays `done`")
end

-- ---------------------------------------------------------------------------
-- S19: a long (>4000-char) multiline objective still starts a goal
-- ---------------------------------------------------------------------------
-- Regression: `/goal <PROMPT>` used to fail for a 9030-char markdown prompt
-- whose fenced code block carries bare `--vad-only` / `--input/--output`
-- tokens: unknown `--...` tokens were rejected as flags, the objective was
-- capped at 4000 chars, and the goal-turn/evaluator prompts clipped it to
-- 2000 chars (dropping the tail). The objective must round-trip verbatim
-- (newlines/indentation included) and reach both prompts whole.

---@param agent_dir string
local function scenario_long_objective(agent_dir)
    step("S19 long multiline objective (>4000 chars, bare --vad-only) starts and reaches both prompts whole")
    local session_dir = RUN_ROOT .. "/s19/sessions"
    local cwd = RUN_ROOT .. "/s19/cwd"
    vim.fn.mkdir(cwd, "p")
    local goal_file = write_goal_config("s19", { enabled = true })

    local fixture = assert(read_file(PLUGIN_ROOT .. "/extensions/fixtures/goal-long-prompt.md"), "S19 fixture readable")
    local objective = fixture:gsub("%s+$", "")
    local tail = "按上述推荐项确认后，我就按第 4 节启动实现与验证。"
    check(#objective > 4000, "S19 the fixture objective is >4000 chars", { chars = #objective })
    check(objective:find("--vad-only", 1, true) ~= nil, "S19 the fixture objective contains --vad-only", {})
    check(objective:find(tail, 1, true) ~= nil, "S19 the fixture objective ends with its unique tail line", {})

    local start_index = #provider.requests
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("Reviewed the long objective; the plan is confirmed and work is complete.")
        end
        if req.kind == "evaluator" then
            return verdict_response({
                verdict = "done",
                reason = "the goal turn reviewed the full objective including its tail and confirmed the plan",
                evidence = {
                    "assistant text: Reviewed the long objective; the plan is confirmed and work is complete.",
                },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S19)")
    check(pinned ~= nil and pinned.success ~= false, "S19 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal " .. objective)
    check(res ~= nil and res.success ~= false, "S19 the /goal command is accepted", {
        res = res,
        stderr = backend.stderr,
    })
    check(
        res.data and res.data.disposition == "handled",
        "S19 /goal is handled (no model run for the command itself)",
        { res = res }
    )

    local achieved = wait_goal(session_dir, function(goal)
        return goal.status == "achieved"
    end, 90000, "S19 goal achieved")
    check(achieved ~= nil, "S19 the long objective reaches `achieved` without extra prompts", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(
        achieved.objective == objective,
        "S19 the persisted objective equals the fixture byte-for-byte",
        { chars = achieved.objective and #achieved.objective or nil, want = #objective }
    )
    check(
        achieved.objective:find("```text\ntranscribe.cpp", 1, true) ~= nil,
        "S19 the persisted objective keeps the fenced code block with newlines",
        {}
    )
    check(achieved.objective:find("--vad-only", 1, true) ~= nil, "S19 the persisted objective keeps --vad-only", {})
    check(
        achieved.objective:find("--input/--output", 1, true) ~= nil,
        "S19 the persisted objective keeps --input/--output",
        {}
    )
    check(achieved.objective:find(tail, 1, true) ~= nil, "S19 the persisted objective keeps its tail", {})
    step("S19 persisted objective is byte-identical to the 9030-char fixture")

    local entries = read_session(session_dir)
    local turns = custom_messages(entries, "pi2_goal_turn")
    check(#turns >= 1, "S19 a `pi2_goal_turn` message was persisted", { count = #turns })
    check(
        type(turns[1].content) == "string" and turns[1].content:find("按上述推荐项确认后", 1, true) ~= nil,
        "S19 the persisted goal-turn message carries the objective tail (no 2000-char clip)",
        { content = type(turns[1].content) == "string" and turns[1].content:sub(-300) or turns[1].content }
    )
    check(
        turns[1].content:find("--vad-only", 1, true) ~= nil,
        "S19 the persisted goal-turn message carries --vad-only",
        {}
    )

    local requests = requests_since(start_index)
    local goal_turn_one = nil
    for _, req in ipairs(requests_of_kind(requests, "goal")) do
        if req.turn == 1 then
            goal_turn_one = req
            break
        end
    end
    check(goal_turn_one ~= nil, "S19 a turn-1 goal request reached the provider", {})
    check(
        (goal_turn_one.goal_prompt ~= "" and goal_turn_one.goal_prompt or goal_turn_one.user_all):find(
            "按上述推荐项确认后",
            1,
            true
        ) ~= nil,
        "S19 the first goal-turn request carries the objective tail (catches the 2000-char clip / packSections starvation)",
        { user = goal_turn_one.user:sub(1, 300) }
    )
    check(
        (goal_turn_one.goal_prompt ~= "" and goal_turn_one.goal_prompt or goal_turn_one.user_all):find(
            "--vad-only",
            1,
            true
        ) ~= nil,
        "S19 the first goal-turn request carries --vad-only",
        {}
    )

    local evaluators = requests_of_kind(requests, "evaluator")
    check(#evaluators >= 1, "S19 the evaluator was consulted", { count = #evaluators })
    check(
        evaluators[1].user:find("按上述推荐项确认后", 1, true) ~= nil,
        "S19 the evaluator request carries the objective tail (default evaluator_max_chars=20000 fits the 9030-char objective whole)",
        { user = evaluators[1].user:sub(1, 300) }
    )
    step("S19 goal-turn + evaluator prompts carry the full long objective")

    stop_backend(backend)
end

-- ---------------------------------------------------------------------------
-- S10: ownership — a user turn settled while an evaluation is in flight
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_ownership(agent_dir)
    step("S10 ownership: a user turn settled during an evaluation is not charged or evaluated")
    local session_dir = RUN_ROOT .. "/s10/sessions"
    local cwd = RUN_ROOT .. "/s10/cwd"
    local goal_file = write_goal_config("s10", { enabled = true })
    local start_index = #provider.requests

    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("goal turn work")
        end
        if req.kind == "evaluator" then
            if req.turn == 1 then
                return verdict_response({
                    verdict = "continue",
                    reason = "still working",
                    evidence = { "goal turn 1 work" },
                    progress = true,
                })
            end
            return verdict_response({
                verdict = "done",
                reason = "finished",
                evidence = { "goal turn 2 work" },
                progress = true,
            })
        end
        return text_response("user turn reply")
    end
    provider.delay = function(req)
        if req.kind == "evaluator" and req.turn == 1 then
            return 1000
        end
        return 0
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S10)")
    check(pinned ~= nil and pinned.success ~= false, "S10 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal reach the outcome --done 'the outcome is reached' --turns 4")
    check(res ~= nil and res.success ~= false, "S10 the /goal command is accepted", { res = res })

    local evaluator_seen = false
    vim.wait(20000, function()
        for index = start_index + 1, #provider.requests do
            local r = provider.requests[index]
            if r.kind == "evaluator" and r.turn == 1 then
                evaluator_seen = true
                return true
            end
        end
        return false
    end, 25)
    check(evaluator_seen, "S10 the first evaluator call is in flight (delayed response)", {
        stderr = backend.stderr,
    })

    -- The agent is idle while the extension awaits the delayed evaluator: a
    -- user turn runs and settles during that window.
    local user_res = send_prompt(backend, "user interjection")
    check(user_res ~= nil and user_res.success ~= false, "S10 the user prompt is accepted", { res = user_res })

    local terminal = wait_goal(session_dir, function(goal)
        return goal.status ~= "active"
    end, 60000, "S10 terminal goal state")
    check(terminal ~= nil and terminal.status == "achieved", "S10 the goal reaches achieved", {
        goal = terminal,
        notifies = notify_messages(backend),
    })
    check(terminal.turns_used == 2, "S10 both goal turns are counted and the user turn is not", { goal = terminal })
    local requests = requests_since(start_index)
    local evaluators = requests_of_kind(requests, "evaluator")
    check(#evaluators == 2, "S10 the user turn produced no extra evaluation", { count = #evaluators })
    local history = terminal.history or {}
    check(#history == 2, "S10 history holds exactly the two goal-turn verdicts", { history = history })
    provider.delay = nil

    local entries = read_session(session_dir)
    local saw_user = false
    for _, entry in ipairs(entries) do
        if entry.type == "message" and type(entry.message) == "table" and entry.message.role == "user" then
            if content_text(entry.message.content):find("user interjection", 1, true) ~= nil then
                saw_user = true
            end
        end
    end
    check(saw_user, "S10 the user interjection is part of the session transcript")
    stop_backend(backend)
    step("S10 ownership: user turn settled during evaluation -> not charged, goal continues")
end

-- ---------------------------------------------------------------------------
-- S11: token budget
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_token_budget(agent_dir)
    step("S11 token budget: --tokens pauses before the evaluator is paid")
    local session_dir = RUN_ROOT .. "/s11/sessions"
    local cwd = RUN_ROOT .. "/s11/cwd"
    local goal_file = write_goal_config("s11", { enabled = true })
    local start_index = #provider.requests
    provider.delay = nil
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("doing the work", { input = 100, output = 50 })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S11)")
    check(pinned ~= nil and pinned.success ~= false, "S11 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal do the work --done 'work is done' --turns 5 --tokens 150")
    check(res ~= nil and res.success ~= false, "S11 the /goal command is accepted", { res = res })

    local paused = wait_goal(session_dir, function(goal)
        return goal.status == "paused"
    end, 30000, "S11 token budget pause")
    check(paused ~= nil, "S11 the goal pauses on the token budget", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(paused.paused_reason == "budget_exhausted", "S11 the pause reason is budget_exhausted", { goal = paused })
    check(paused.budget_hit == "tokens", "S11 the hit dimension is tokens", { goal = paused })
    check(paused.max_tokens == 150, "S11 the token budget is 150", { goal = paused })
    local usage = paused.turn_usage or {}
    check((usage.total_tokens or 0) >= 150, "S11 turn_usage accumulated the turn's tokens", { usage = usage })
    local evaluators = requests_of_kind(requests_since(start_index), "evaluator")
    check(#evaluators == 0, "S11 an exhausted token budget never calls the evaluator", { count = #evaluators })
    check(
        wait_notify(backend, "token budget exhausted", 5000) ~= nil,
        "S11 the pause notification names the token budget",
        { notifies = notify_messages(backend) }
    )
    stop_backend(backend)
    step("S11 token budget: paused(budget_exhausted, budget_hit=tokens), evaluator not called")
end

-- ---------------------------------------------------------------------------
-- S12: cost budget
-- ---------------------------------------------------------------------------

---@param source_agent_dir string
---@param dest_agent_dir string
local function write_priced_agent_dir(source_agent_dir, dest_agent_dir)
    vim.fn.mkdir(dest_agent_dir, "p")
    local models = vim.json.decode(assert(read_file(source_agent_dir .. "/models.json")))
    models.providers[PROVIDER].models[1].cost = { input = 1000, output = 1000, cacheRead = 0, cacheWrite = 0 }
    write_file(dest_agent_dir .. "/models.json", vim.json.encode(models))
    write_file(
        dest_agent_dir .. "/settings.json",
        vim.json.encode({ defaultProvider = PROVIDER, defaultModel = MODEL_ID })
    )
    return dest_agent_dir
end

---@param agent_dir string
local function scenario_cost_budget(agent_dir)
    step("S12 cost budget: --cost pauses before the evaluator is paid")
    local session_dir = RUN_ROOT .. "/s12/sessions"
    local cwd = RUN_ROOT .. "/s12/cwd"
    local priced_agent_dir = write_priced_agent_dir(agent_dir, RUN_ROOT .. "/s12/agent")
    local goal_file = write_goal_config("s12", { enabled = true })
    local start_index = #provider.requests
    provider.delay = nil
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("doing the work", { input = 100, output = 50 })
        end
        return text_response("unexpected request")
    end

    local backend = start_backend({
        session_dir = session_dir,
        cwd = cwd,
        goal_file = goal_file,
        agent_dir = priced_agent_dir,
    })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S12)")
    check(pinned ~= nil and pinned.success ~= false, "S12 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal do the work --done 'work is done' --turns 5 --cost 0.001")
    check(res ~= nil and res.success ~= false, "S12 the /goal command is accepted", { res = res })

    local paused = wait_goal(session_dir, function(goal)
        return goal.status == "paused"
    end, 30000, "S12 cost budget pause")
    check(paused ~= nil, "S12 the goal pauses on the cost budget", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(paused.paused_reason == "budget_exhausted", "S12 the pause reason is budget_exhausted", { goal = paused })
    check(paused.budget_hit == "cost", "S12 the hit dimension is cost", { goal = paused })
    local usage = paused.turn_usage or {}
    check((usage.cost or 0) > 0, "S12 turn_usage carries a positive cost", { usage = usage })
    local evaluators = requests_of_kind(requests_since(start_index), "evaluator")
    check(#evaluators == 0, "S12 an exhausted cost budget never calls the evaluator", { count = #evaluators })
    stop_backend(backend)
    step("S12 cost budget: paused(budget_exhausted, budget_hit=cost), evaluator not called")
end

-- ---------------------------------------------------------------------------
-- S13: wall-clock budget
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_wall_budget(agent_dir)
    step("S13 wall-clock budget: --time 1s pauses after a turn that took longer")
    local session_dir = RUN_ROOT .. "/s13/sessions"
    local cwd = RUN_ROOT .. "/s13/cwd"
    local goal_file = write_goal_config("s13", { enabled = true })
    local start_index = #provider.requests
    provider.delay = nil
    provider.script = function(req)
        if req.kind == "goal" then
            if req.last_role == "tool" then
                return text_response("done waiting")
            end
            return tool_call_response("bash", { command = "sleep 1.2" })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S13)")
    check(pinned ~= nil and pinned.success ~= false, "S13 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal wait for a moment --done 'waited' --turns 5 --time 1s")
    check(res ~= nil and res.success ~= false, "S13 the /goal command is accepted", { res = res })

    local paused = wait_goal(session_dir, function(goal)
        return goal.status == "paused"
    end, 30000, "S13 wall budget pause")
    check(paused ~= nil, "S13 the goal pauses on the wall-clock budget", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(paused.paused_reason == "budget_exhausted", "S13 the pause reason is budget_exhausted", { goal = paused })
    check(paused.budget_hit == "wall", "S13 the hit dimension is wall", { goal = paused })
    local evaluators = requests_of_kind(requests_since(start_index), "evaluator")
    check(#evaluators == 0, "S13 an exhausted wall budget never calls the evaluator", { count = #evaluators })
    check(
        wait_notify(backend, "wall-clock budget exhausted", 5000) ~= nil,
        "S13 the pause notification names the wall clock",
        { notifies = notify_messages(backend) }
    )
    stop_backend(backend)
    step("S13 wall budget: paused(budget_exhausted, budget_hit=wall), evaluator not called")
end

-- ---------------------------------------------------------------------------
-- S14: verify dual record + no-progress pause
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_verify_no_progress(agent_dir)
    step("S14 verify fails: both verdicts kept, progress=false, no_progress pause at the limit")
    local session_dir = RUN_ROOT .. "/s14/sessions"
    local cwd = RUN_ROOT .. "/s14/cwd"
    local goal_file = write_goal_config("s14", { enabled = true, no_progress_limit = 2 })
    local log = cwd .. "/verify-runs.log"
    vim.fn.delete(log)
    local start_index = #provider.requests
    provider.delay = nil
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("I consider the work finished.")
        end
        if req.kind == "evaluator" then
            return verdict_response({
                verdict = "done",
                reason = "the assistant says the work is finished",
                evidence = { "assistant text: I consider the work finished" },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S14)")
    check(pinned ~= nil and pinned.success ~= false, "S14 the fake model is selected", { stderr = backend.stderr })

    local verify = "echo ran >> " .. log .. "; exit 1"
    local res = send_prompt(backend, "/goal prove it --done 'verify passes' --turns 10 --verify '" .. verify .. "'")
    check(res ~= nil and res.success ~= false, "S14 the /goal command is accepted", { res = res })

    local paused = wait_goal(session_dir, function(goal)
        return goal.status == "paused"
    end, 60000, "S14 no-progress pause")
    check(paused ~= nil, "S14 the goal pauses after repeated failing verifies", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(paused.paused_reason == "no_progress", "S14 the pause reason is no_progress", { goal = paused })
    check(paused.turns_used == 2, "S14 two turns were used (the verify failure counts as no progress)", {
        goal = paused,
    })
    local history = paused.history or {}
    check(#history == 4, "S14 two turns record four verdicts (evaluator done + verify continue each)", {
        history = history,
    })
    check(
        history[1].verdict == "done" and history[1].source == "evaluator" and history[1].progress == true,
        "S14 turn 1 keeps the evaluator's done verdict",
        { record = history[1] }
    )
    check(
        history[2].verdict == "continue"
            and history[2].source == "verify"
            and history[2].progress == false
            and history[2].evaluator_progress == true,
        "S14 turn 1 verify record is progress=false with evaluator_progress=true",
        { record = history[2] }
    )
    check(
        history[3].verdict == "done" and history[3].source == "evaluator",
        "S14 turn 2 keeps the evaluator's done verdict",
        { record = history[3] }
    )
    check(
        history[4].verdict == "continue" and history[4].source == "verify" and history[4].progress == false,
        "S14 turn 2 verify record is progress=false",
        { record = history[4] }
    )
    check(
        paused.last_verdict.source == "verify" and paused.last_verdict.progress == false,
        "S14 the verify record is the effective last_verdict",
        { last = paused.last_verdict }
    )
    local evaluators = requests_of_kind(requests_since(start_index), "evaluator")
    check(#evaluators == 2, "S14 the evaluator ran once per turn", { count = #evaluators })
    local runs = 0
    for _ in (read_file(log) or ""):gmatch("[^\n]+") do
        runs = runs + 1
    end
    check(runs == 2, "S14 verify ran once per evaluated turn", { runs = runs })
    stop_backend(backend)
    step("S14 verify failures: dual records, progress=false, paused(no_progress) at the limit")
end

-- ---------------------------------------------------------------------------
-- S15: plan artifact (in pi's session directory)
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_plan_file(agent_dir)
    step("S15 plan artifact: session-dir plan reaches the next goal turn and the evaluator, never persisted")
    local session_dir = RUN_ROOT .. "/s15/sessions"
    local cwd = RUN_ROOT .. "/s15/cwd"
    local goal_file = write_goal_config("s15", { enabled = true })
    local start_index = #provider.requests
    provider.delay = nil
    local wrote_plan = false
    local env_plan_path = nil
    provider.script = function(req)
        if req.kind == "goal" then
            if req.turn == 1 and not wrote_plan then
                -- The harness only injects a plan whose FIRST line is the
                -- ownership marker for the CURRENT goal; take the real id from
                -- this request's goal-turn header (`goal: <id>;`) instead of
                -- hardcoding one. The plan path comes from the prompt's
                -- `Keep the plan file at <path> current` instruction: absolute
                -- path inside the session directory.
                local goal_id = req.goal_prompt:match("goal: ([%w-]+);")
                assert(goal_id ~= nil, "S15 could not read the current goal id from the goal-turn header")
                local plan_path = req.goal_prompt:match("Keep the plan file at (%S+) current")
                assert(plan_path ~= nil and plan_path:sub(1, 1) == "/", "S15 could not read the session plan path")
                env_plan_path = plan_path
                wrote_plan = true
                -- Parent dir is the session dir (exists); write via bash like a
                -- real model would. Quote single path; prompt paths contain no '.
                return tool_call_response("bash", {
                    command = "printf '<!-- pi2-goal: "
                        .. goal_id
                        .. " -->\\nPLAN_SENTINEL_A1\\n' > '"
                        .. plan_path
                        .. "'",
                })
            end
            return text_response("plan written and work finished")
        end
        if req.kind == "evaluator" then
            if req.turn == 1 then
                return verdict_response({
                    verdict = "continue",
                    reason = "plan written, work continues",
                    evidence = { "wrote the session plan file" },
                    progress = true,
                })
            end
            return verdict_response({
                verdict = "done",
                reason = "finished",
                evidence = { "plan file written" },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S15)")
    check(pinned ~= nil and pinned.success ~= false, "S15 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal build the feature --done 'feature built' --turns 3")
    check(res ~= nil and res.success ~= false, "S15 the /goal command is accepted", { res = res })

    local achieved = wait_goal(session_dir, function(goal)
        return goal.status == "achieved"
    end, 60000, "S15 goal achieved")
    check(achieved ~= nil, "S15 the goal achieves", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(env_plan_path ~= nil, "S15 the fake model captured the session plan path from the prompt", {})
    check(
        env_plan_path ~= nil and env_plan_path:sub(1, #session_dir) == session_dir,
        "S15 the plan path is inside the pi session directory",
        { plan_path = env_plan_path, session_dir = session_dir }
    )
    check(uv.fs_stat(cwd .. "/.pi/goal.md") == nil, "S15 no plan file is written under the session cwd")
    check(uv.fs_stat(env_plan_path) == nil, "S15 the session plan file is cleaned up once the goal is achieved", {
        plan_path = env_plan_path,
    })

    local requests = requests_since(start_index)
    local goals = requests_of_kind(requests, "goal")
    local turn_two = nil
    for _, r in ipairs(goals) do
        if r.turn == 2 then
            turn_two = r
        end
    end
    check(turn_two ~= nil, "S15 the turn 2 goal request was sent", { count = #goals })
    check(
        turn_two.user_all:find("The goal plan file currently says", 1, true) ~= nil,
        "S15 the next goal turn carries the transient plan note",
        { user = turn_two.user_all }
    )
    check(
        turn_two.user_all:find("PLAN_SENTINEL_A1", 1, true) ~= nil,
        "S15 the transient plan note carries the plan body",
        { user = turn_two.user_all }
    )
    local evaluators = requests_of_kind(requests, "evaluator")
    local last_evaluator = evaluators[#evaluators]
    check(
        last_evaluator ~= nil
            and last_evaluator.user:find("Plan file (the agent's own claims, not evidence):", 1, true) ~= nil
            and last_evaluator.user:find("PLAN_SENTINEL_A1", 1, true) ~= nil,
        "S15 the evaluator prompt carries the plan section",
        { user = last_evaluator and last_evaluator.user or "" }
    )
    for _, message in ipairs(custom_messages(read_session(session_dir), "pi2_goal_turn")) do
        local content = type(message.content) == "string" and message.content or ""
        check(
            content:find("PLAN_SENTINEL_A1", 1, true) == nil,
            "S15 the persisted goal-turn message never carries the plan body",
            { content = content }
        )
    end
    stop_backend(backend)
    step("S15 plan artifact: transient note in next turn + evaluator, absent from persisted messages")
end

-- ---------------------------------------------------------------------------
-- S16: pluggable stop policy
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_stop_policy(agent_dir)
    step("S16 stop policy: a command overrides the verdict; garbage output fails open to the evaluator")
    local s16 = RUN_ROOT .. "/s16"
    vim.fn.mkdir(s16, "p")
    local capture = s16 .. "/payload.json"
    local done_script = s16 .. "/policy-done.sh"
    write_file(
        done_script,
        "cat > '"
            .. capture
            .. "'\nprintf '%s' '"
            .. '{"verdict":"done","reason":"policy says done","evidence":["policy evidence"],"progress":true}'
            .. "'\n"
    )
    local goal_file = write_goal_config("s16a", {
        enabled = true,
        stop_policy = { command = "sh '" .. done_script .. "'", timeout_ms = 5000 },
    })
    local session_dir = RUN_ROOT .. "/s16a/sessions"
    local cwd = RUN_ROOT .. "/s16a/cwd"
    provider.delay = nil
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("doing work")
        end
        if req.kind == "evaluator" then
            return verdict_response({
                verdict = "continue",
                reason = "not done yet",
                evidence = { "work in progress" },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend =
        start_backend({ session_dir = session_dir, cwd = cwd, goal_file = goal_file, agent_dir = agent_dir })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S16a)")
    check(pinned ~= nil and pinned.success ~= false, "S16 the fake model is selected", { stderr = backend.stderr })

    local res = send_prompt(backend, "/goal do the work --done 'work done' --turns 4")
    check(res ~= nil and res.success ~= false, "S16 the /goal command is accepted", { res = res })

    local achieved = wait_goal(session_dir, function(goal)
        return goal.status == "achieved"
    end, 30000, "S16a policy override achieved")
    check(achieved ~= nil, "S16 the policy overrides the evaluator's continue to done", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    check(achieved.turns_used == 1, "S16 the policy override finishes on turn 1", { goal = achieved })
    check(
        achieved.last_verdict ~= nil
            and achieved.last_verdict.verdict == "done"
            and tostring(achieved.last_verdict.reason):find("policy says done", 1, true) ~= nil,
        "S16 the effective verdict carries the policy's verdict and reason",
        { last = achieved.last_verdict }
    )
    local payload = read_file(capture) or ""
    check(
        payload:find('"verdict":{"verdict":"continue"', 1, true) ~= nil,
        "S16 the policy received the evaluator verdict JSON on stdin",
        { payload = payload }
    )
    local payload_plan_path = payload:match('"plan_path":"([^"]*)"')
    check(
        payload_plan_path ~= nil and payload_plan_path ~= "" and payload_plan_path ~= ".pi/goal.md",
        "S16 the policy payload carries a non-empty session plan path (not the legacy cwd path)",
        { payload = payload }
    )
    check(
        payload_plan_path ~= nil and payload_plan_path:sub(1, #session_dir) == session_dir,
        "S16 the policy plan_path is inside the pi session directory",
        { plan_path = payload_plan_path, session_dir = session_dir }
    )
    stop_backend(backend)

    -- A policy whose output is unusable fails open: the evaluator's verdicts stand.
    local garbage_script = s16 .. "/policy-garbage.sh"
    write_file(garbage_script, "cat >/dev/null\nprintf '%s' 'this is not json'\n")
    local goal_file_b = write_goal_config("s16b", {
        enabled = true,
        stop_policy = { command = "sh '" .. garbage_script .. "'", timeout_ms = 5000 },
    })
    local session_dir_b = RUN_ROOT .. "/s16b/sessions"
    local cwd_b = RUN_ROOT .. "/s16b/cwd"
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("doing work")
        end
        if req.kind == "evaluator" then
            if req.turn == 1 then
                return verdict_response({
                    verdict = "continue",
                    reason = "not done yet",
                    evidence = { "work in progress" },
                    progress = true,
                })
            end
            return verdict_response({
                verdict = "done",
                reason = "finished",
                evidence = { "work complete" },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end
    local backend_b = start_backend({
        session_dir = session_dir_b,
        cwd = cwd_b,
        goal_file = goal_file_b,
        agent_dir = agent_dir,
    })
    local pinned_b = pin_model(backend_b, PROVIDER, MODEL_ID, "set_model (S16b)")
    check(pinned_b ~= nil and pinned_b.success ~= false, "S16b the fake model is selected", {
        stderr = backend_b.stderr,
    })
    local res_b = send_prompt(backend_b, "/goal do the work --done 'work done' --turns 4")
    check(res_b ~= nil and res_b.success ~= false, "S16b the /goal command is accepted", { res = res_b })
    local achieved_b = wait_goal(session_dir_b, function(goal)
        return goal.status == "achieved"
    end, 30000, "S16b fail-open achieved")
    check(achieved_b ~= nil, "S16 a garbage policy output is ignored and the evaluator verdicts stand", {
        stderr = backend_b.stderr,
        notifies = notify_messages(backend_b),
    })
    check(achieved_b.turns_used == 2, "S16b the evaluator's continue stands on turn 1 and done on turn 2", {
        goal = achieved_b,
    })
    check(
        table.concat(notify_messages(backend_b), "\n"):find("stop policy", 1, true) ~= nil,
        "S16 the ignored policy output warns once",
        { notifies = notify_messages(backend_b) }
    )
    stop_backend(backend_b)
    step("S16 stop policy: override to done + garbage output fails open")
end

-- ---------------------------------------------------------------------------
-- S17: resume_policy = auto
-- ---------------------------------------------------------------------------

---@param agent_dir string
---@param source_file string a session file from S1
local function scenario_resume_auto(agent_dir, source_file)
    step("S17 resume_policy=auto: an active goal keeps running on resume without a manual resume")
    local recovered_dir = RUN_ROOT .. "/s17/sessions"
    local recovered_cwd = RUN_ROOT .. "/s17/cwd"
    vim.fn.mkdir(recovered_dir, "p")
    vim.fn.mkdir(recovered_cwd, "p")
    local copy = recovered_dir .. "/" .. vim.fn.fnamemodify(source_file, ":t")
    truncate_session_at(source_file, copy, function(entry)
        if entry.type ~= "custom" or entry.customType ~= "pi2_goal_state" then
            return false
        end
        local goal = entry_goal(entry)
        return goal ~= nil and goal.status == "active"
    end, "S17 S1's transcript holds an active goal state to truncate at")

    local goal_file = write_goal_config("s17", { enabled = true, resume_policy = "auto" })
    local start_index = #provider.requests
    provider.delay = nil
    provider.script = function(req)
        if req.kind == "goal" then
            return text_response("resumed work")
        end
        if req.kind == "evaluator" then
            return verdict_response({
                verdict = "done",
                reason = "resumed goal finished",
                evidence = { "resumed work" },
                progress = true,
            })
        end
        return text_response("unexpected request")
    end

    local backend = start_backend({
        session_dir = recovered_dir .. "/live",
        cwd = recovered_cwd,
        goal_file = goal_file,
        agent_dir = agent_dir,
    })
    local pinned = pin_model(backend, PROVIDER, MODEL_ID, "set_model (S17)")
    check(pinned ~= nil and pinned.success ~= false, "S17 the fake model is selected", { stderr = backend.stderr })

    local since = switch_session(backend, copy, "S17 the truncated session is resumed")
    local digest_event = wait_event(backend, function(ev)
        if ev.type ~= "entry_appended" or ev._n <= since then
            return false
        end
        local entry = ev.entry
        return type(entry) == "table" and entry.type == "custom" and entry.customType == "pi2_goal_digest"
    end, 30000, "S17 resume digest")
    check(digest_event ~= nil, "S17 resuming emits a digest", { stderr = backend.stderr })
    local digest_goal = entry_goal(digest_event.entry)
    check(
        digest_goal ~= nil and digest_goal.status == "active",
        "S17 resume_policy=auto keeps the restored goal active",
        { goal = digest_goal }
    )

    local achieved = wait_goal(recovered_dir, function(goal)
        return goal.status == "achieved"
    end, 60000, "S17 auto-resumed goal achieved")
    check(achieved ~= nil, "S17 an automatic goal turn starts on resume and achieves", {
        stderr = backend.stderr,
        notifies = notify_messages(backend),
    })
    local since_requests = requests_since(start_index)
    local kinds = {}
    for _, r in ipairs(since_requests) do
        kinds[#kinds + 1] = tostring(r.kind) .. ":" .. tostring(r.turn)
    end
    local states = custom_entries(read_session(recovered_dir), "pi2_goal_state")
    local state_summary = {}
    for _, entry in ipairs(states) do
        local g = entry_goal(entry)
        state_summary[#state_summary + 1] = g
                and (g.status .. "/" .. tostring(g.turns_used) .. "@" .. tostring(entry._file))
            or "null"
    end
    local goals = requests_of_kind(since_requests, "goal")
    check(#goals >= 1, "S17 the auto-resumed goal sent a goal turn request without a user prompt", {
        count = #goals,
        kinds = table.concat(kinds, ","),
        states = table.concat(state_summary, ","),
        achieved_turns = achieved and achieved.turns_used or nil,
        usage = achieved and achieved.evaluator_usage or nil,
        model = achieved and achieved.evaluator_usage and "n/a" or nil,
        history = achieved and achieved.history or nil,
        stderr = backend.stderr,
    })
    stop_backend(backend)
    step("S17 resume_policy=auto: active on load, goal turn ran, achieved")
end

-- ---------------------------------------------------------------------------
-- S18: corrupt runtime config fails closed / last-good
-- ---------------------------------------------------------------------------

---@param agent_dir string
local function scenario_corrupt_config(agent_dir)
    step("S18 corrupt runtime config: /goal stays registered and reports disabled; no turn/digest/state")
    local session_dir = RUN_ROOT .. "/s18/sessions"
    local cwd = RUN_ROOT .. "/s18/cwd"
    local bad = RUN_ROOT .. "/s18-bad-goal.json"
    write_file(bad, "{not json")
    local requests_before = #provider.requests
    provider.delay = nil
    provider.script = function()
        return text_response("no goal turn should have started")
    end

    local backend = start_backend({ session_dir = session_dir, cwd = cwd, goal_file = bad, agent_dir = agent_dir })
    local commands = get_commands(backend)
    check(
        commands.goal ~= nil,
        "S18 a corrupt config still registers /goal so it can report the problem",
        { commands = commands }
    )
    local since = #backend.events
    run_goal_command(backend, "status")
    check(
        wait_notify(backend, "Goal extension is disabled", 10000, since) ~= nil,
        "S18 /goal reports the disabled extension",
        { notifies = notify_messages(backend) }
    )
    vim.wait(1500, function()
        return false
    end)
    local entries = read_session(session_dir)
    check(#custom_entries(entries, "pi2_goal_digest") == 0, "S18 a fail-closed extension emits no digest", {})
    check(#custom_entries(entries, "pi2_goal_state") == 0, "S18 a fail-closed extension persists no state", {})
    check(#provider.requests == requests_before, "S18 a fail-closed extension starts no turn", {})
    stop_backend(backend)

    -- Last-good: a config that parsed once keeps working after the file is broken.
    local good = write_goal_config("s18-lastgood", { enabled = true })
    local session_dir_b = RUN_ROOT .. "/s18b/sessions"
    local cwd_b = RUN_ROOT .. "/s18b/cwd"
    local backend_b =
        start_backend({ session_dir = session_dir_b, cwd = cwd_b, goal_file = good, agent_dir = agent_dir })
    local pinned = pin_model(backend_b, PROVIDER, MODEL_ID, "set_model (S18b)")
    check(pinned ~= nil and pinned.success ~= false, "S18b the fake model is selected", { stderr = backend_b.stderr })
    local before_status = #backend_b.events
    run_goal_command(backend_b, "status")
    check(
        wait_notify(backend_b, "No goal in this session", 10000, before_status) ~= nil,
        "S18b a valid config responds to /goal status",
        { notifies = notify_messages(backend_b) }
    )
    write_file(good, "{now broken")
    local after_status = #backend_b.events
    run_goal_command(backend_b, "status")
    check(
        wait_notify(backend_b, "No goal in this session", 10000, after_status) ~= nil,
        "S18b the last good config keeps working after the file is broken",
        { notifies = notify_messages(backend_b) }
    )
    check(
        not table.concat(notify_messages(backend_b), "\n"):find("Goal extension is disabled", 1, true),
        "S18b the broken file does not disable a session that already read a good config",
        { notifies = notify_messages(backend_b) }
    )
    stop_backend(backend_b)
    step("S18 corrupt config: fail-closed at load + last-good kept after a later corruption")
end

-- ---------------------------------------------------------------------------

local function main()
    check(vim.fn.executable("pi") == 1, "pi binary not found in PATH (required for this e2e)")
    vim.fn.mkdir(RUN_ROOT, "p")
    local agent_dir = RUN_ROOT .. "/agent"

    local started = start_provider()
    local addr = started.server:getsockname()
    local port = type(addr) == "table" and addr.port or nil
    check(type(port) == "number" and port > 0, "the fake provider bound a port", { addr = addr })
    write_agent_dir(agent_dir, port)
    step(("fake provider on 127.0.0.1:%d, agent dir %s"):format(port, agent_dir))

    local s1_session = scenario_full_loop(agent_dir)
    scenario_verify_gate(agent_dir)
    scenario_commands(agent_dir)
    scenario_recovery(agent_dir, s1_session)
    scenario_disabled(agent_dir)
    scenario_goal_title(agent_dir)
    scenario_digest_rule(agent_dir, s1_session)
    scenario_branch_switch(agent_dir, s1_session)
    scenario_verify_output_cap(agent_dir)
    scenario_ownership(agent_dir)
    scenario_token_budget(agent_dir)
    scenario_cost_budget(agent_dir)
    scenario_wall_budget(agent_dir)
    scenario_verify_no_progress(agent_dir)
    scenario_plan_file(agent_dir)
    scenario_stop_policy(agent_dir)
    scenario_resume_auto(agent_dir, s1_session)
    scenario_corrupt_config(agent_dir)
    scenario_long_objective(agent_dir)

    print(
        (
            "ALL goal cases passed (%d scripted provider requests): /goal is an extension command,\n"
            .. "goal turns and verdicts are persisted as custom entries/messages, evaluator calls carry\n"
            .. "no tools, verify gates `done` and feeds its failure into the next turn, the budget/\n"
            .. "pause/resume/clear guardrails behave, a resumed session re-emits its paused(recovered)\n"
            .. "digest, a goal-only session gets an auto title from title.ts, resuming a goal-less\n"
            .. "session writes no redundant digest while an achieved goal still re-emits one, and a\n"
            .. "/tree branch switch back to a pre-goal leaf still appends a {goal:null} digest, and a\n"
            .. "verbose but green (exit 0) verify still achieves despite exceeding the output cap, and a\n"
            .. "long (>4000-char) multiline objective with bare --vad-only reaches the goal-turn and\n"
            .. "evaluator prompts whole — in %.2fs"
        ):format(#provider.requests, (uv.hrtime() - run_started) / 1e9)
    )
    print("RUN_ROOT kept for debugging: " .. RUN_ROOT)
end

local ok, err = pcall(main)
for _, backend in ipairs(active_backends) do
    stop_backend(backend)
end
if provider.server ~= nil then
    pcall(provider.server.close, provider.server)
end
if not ok then
    io.stderr:write("e2e goal: " .. tostring(err) .. "\n")
    io.stderr:write("debug artifacts: " .. RUN_ROOT .. "\n")
    vim.cmd("cq 1")
end
vim.cmd("cq 0")
