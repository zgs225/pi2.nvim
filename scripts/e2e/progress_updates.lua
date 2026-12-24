-- Headless e2e: the bundled progress-updates extension, on the WIRE and on disk.
--
-- The extension has two layers, and the contract each one must keep is
-- observable in a real `pi --mode rpc` child driven by a scripted fake
-- OpenAI-compatible provider:
--
--   L1  before_agent_start appends a byte-constant guideline to the structured
--       prompt sections (never a forced systemPrompt), so the leading system
--       message is identical on every request and carries no duplicate copy.
--   L2  context_with_system appends one transient `user` reminder at the tail
--       of the messages array once 5 toolCall blocks have accumulated since
--       the last visible assistant text / reminder, caps consecutive reminders
--       at 3, and resets on visible text or a new user message. Because it is
--       context_with_system (after pi restores mid-conversation system
--       patches) and not `context`, the cached prefix — including a
--       mid-conversation system patch — stays byte-identical.
--
-- Groups:
--   A   three plain-text prompts, progress extension only: every request has
--       exactly one system message at index 1, byte-identical across the three,
--       carrying the PROGRESS_GUIDELINE keywords; no mid-conversation system
--       message is introduced.
--   B1  one prompt, 11 provider turns: requests 1..5 carry no reminder; request
--       6 carries PROGRESS_REMINDER as the LAST message (role user, exact
--       full text); provider answers with text + toolCall in ONE assistant
--       message; requests 7..10 carry no reminder (visible text reset); request
--       11 carries the reminder again; the reminder requests are exactly 6 and
--       11; each reminder request preserves the previous non-system messages
--       as a prefix + new turn messages with the reminder at the tail; the
--       session JSONL contains no reminder text but its system sections carry
--       the L1 guideline.
--   B2  one prompt, 21 provider turns: the model ignores every reminder, so
--       reminders land exactly on requests 6, 11 and 16 (cap 3), and requests
--       17..21 carry none.
--   C   progress + a temporary helper extension that sets a mid-conversation
--       `sections.midtest = "MID_SYSTEM_PATCH"` on the second
--       before_agent_start. R1 is plain text; the second prompt runs R2..R7
--       with tool calls on R2..R6 and the reminder on R7. R6 and R7 have the
--       same system messages at the same indexes with byte-identical content
--       (including the second, mid-conversation system message carrying
--       MID_SYSTEM_PATCH), R6's non-system list is a deep-equal prefix of R7's,
--       and the only extra message after the new turn's messages is the tail
--       PROGRESS_REMINDER. The JSONL holds no reminder.
--   D   the real todo extension is active and the model writes a todo list
--       first: every later request carries a synthetic `[todo]` user note at
--       the tail (another extension's context hook runs before ours). The note
--       must be ignored by the counting scan — the reminder still fires at
--       request 6 after 5 tool calls, with the todo note just before it.
--   P   the real production argv from `Cli.command` (with `Config.setup({})`):
--       extension order has search-tools / parallel-tools / progress-updates
--       ahead of the force-systemPrompt extensions (vision / todo / subagent),
--       and the first request's system message simultaneously carries the
--       progress guideline, the search rule, the parallel guideline, the todo
--       note and the subagent note, with clean stderr.
--
-- The 120 s time trigger is covered by `extensions/progress-updates-core.test.ts`
-- (this script asserts no wall-clock thresholds); the 5-call threshold, visible-
-- text reset and consecutive cap are what the fake-provider wire proves here.
--
-- Needs the pi binary only (fake provider, no account) — CI-safe:
--
--   nvim --headless -u tests/minimal_init.lua -l scripts/e2e/progress_updates.lua
--
-- Exit codes follow `tests/e2e_deps.lua` (0 pass, 1 failure, 2 missing dep in
-- gate mode, 3 skip).

local deps = require("e2e_deps")

local uv = vim.uv

local PLUGIN_ROOT = vim.fn.fnamemodify(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"), ":h:h:h")
local PROGRESS_EXTENSION = PLUGIN_ROOT .. "/extensions/progress-updates.ts"
local TODO_EXTENSION = PLUGIN_ROOT .. "/extensions/todo.ts"
local RUN_ROOT = vim.fn.tempname() .. "-progress-updates"

local PROVIDER = "e2esys"
local MODEL_ID = "e2e-model"

-- Frozen contract strings.
local GUIDELINE_KEYWORDS = {
    "collapsed summary of consecutive tool calls",
    "one-sentence progress update",
    "never end your turn to wait",
}
local REMINDER_MARKER = "[progress]"
local REMINDER_KEYWORDS = {
    "Write one short sentence",
    "next tool call in the same assistant message",
}
local PROGRESS_REMINDER = table.concat({
    "[progress] Several tool calls have run since your last user-visible update.",
    "The user only sees a collapsed summary of that work.",
    "Write one short sentence in your assistant text (what you found or did, and what comes next), then continue with the next tool call in the same assistant message.",
}, " ")

io.stdout:setvbuf("no")
local run_started = uv.hrtime()
local last_step = run_started

---@return number elapsed seconds since the previous step marker
local function step(name)
    local t = uv.hrtime()
    print(string.format("[step] %-58s +%6.2fs (total %7.2fs)", name, (t - last_step) / 1e9, (t - run_started) / 1e9))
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

-- ---------------------------------------------------------------------------
-- The scripted fake provider (OpenAI chat-completions, streamed).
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

---@param prompt_tokens integer
---@return string
local function sse_usage_chunk(prompt_tokens)
    local completion = 5
    return ('data: {"id":"chatcmpl-e2e","object":"chat.completion.chunk","created":0,"model":"%s","choices":[],"usage":{"prompt_tokens":%d,"completion_tokens":%d,"total_tokens":%d}}\n\n'):format(
        MODEL_ID,
        prompt_tokens,
        completion,
        prompt_tokens + completion
    )
end

---@param text string
---@return string
local function text_response(text)
    return sse_headers()
        .. sse_chunk(vim.json.encode({ role = "assistant", content = text }))
        .. sse_chunk("{}", "stop")
        .. sse_usage_chunk(100)
        .. "data: [DONE]\n\n"
end

local call_seq = 0

---@return string
local function next_call_id()
    call_seq = call_seq + 1
    return ("call_progress_%d"):format(call_seq)
end

---@param name string
---@param args table
---@param call_id string
---@return string
local function tool_call_response(name, args, call_id)
    local arguments = vim.json.encode(vim.json.encode(args))
    return sse_headers()
        .. sse_chunk('{"role":"assistant","content":""}')
        .. sse_chunk(
            ('{"tool_calls":[{"index":0,"id":"%s","type":"function","function":{"name":"%s","arguments":%s}}]}'):format(
                call_id,
                name,
                arguments
            )
        )
        .. sse_chunk("{}", "tool_calls")
        .. sse_usage_chunk(100)
        .. "data: [DONE]\n\n"
end

--- One assistant message that carries BOTH visible text and a tool call, the
--- "model cooperates" shape B1 proves resets the progress counter.
---@param text string
---@param name string
---@param args table
---@param call_id string
---@return string
local function text_and_tool_call_response(text, name, args, call_id)
    local arguments = vim.json.encode(vim.json.encode(args))
    return sse_headers()
        .. sse_chunk(vim.json.encode({ role = "assistant", content = text }))
        .. sse_chunk(
            ('{"tool_calls":[{"index":0,"id":"%s","type":"function","function":{"name":"%s","arguments":%s}}]}'):format(
                call_id,
                name,
                arguments
            )
        )
        .. sse_chunk("{}", "tool_calls")
        .. sse_usage_chunk(100)
        .. "data: [DONE]\n\n"
end

---@return string
local function bash_tool_call_response()
    return tool_call_response("bash", { command = "true" }, next_call_id())
end

---@class ProgressE2EProvider
---@field server? uv.uv_tcp_t
---@field requests table[] decoded request bodies, in arrival order
---@field turn integer requests answered since the current scenario started
---@field script fun(turn: integer, request: table): string the SSE answer for a turn

---@type ProgressE2EProvider
local provider = {
    requests = {},
    turn = 0,
    script = function()
        return text_response("hello")
    end,
}

---@param script fun(turn: integer, request: table): string
---@return ProgressE2EProvider
local function start_provider(script)
    provider.script = script
    local server = assert(uv.new_tcp())
    assert(server:bind("127.0.0.1", 0))
    provider.server = server
    assert(server:listen(16, function(err)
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
            -- Scheduled out of the libuv fast context so `vim.json` is used safely.
            vim.schedule(function()
                local ok, decoded = pcall(vim.json.decode, body)
                check(ok and type(decoded) == "table", "the provider received a JSON request body")
                provider.requests[#provider.requests + 1] = decoded
                provider.turn = provider.turn + 1
                local answer = provider.script(provider.turn, decoded)
                pcall(client.write, client, answer, function()
                    pcall(client.close, client)
                end)
            end)
        end)
    end))
    return provider
end

-- ---------------------------------------------------------------------------
-- Fixtures: an isolated agent dir (models.json + settings.json).
-- ---------------------------------------------------------------------------

---@param dir string
---@param port integer
local function write_agent_dir(dir, port)
    vim.fn.mkdir(dir, "p")
    local models = {
        providers = {
            [PROVIDER] = {
                name = "E2ESys",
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
    write_file(dir .. "/models.json", vim.json.encode(models))
    write_file(dir .. "/settings.json", "{}")
end

-- ---------------------------------------------------------------------------
-- RPC backend
-- ---------------------------------------------------------------------------

---@class ProgressE2EBackend
---@field job integer
---@field events table[]
---@field stderr string

---@type ProgressE2EBackend[]
local active_backends = {}

---@param argv string[]
---@param cwd string
---@return ProgressE2EBackend
local function start_backend(argv, cwd)
    ---@type ProgressE2EBackend
    local backend = { job = 0, events = {}, stderr = "" }
    local partial = { out = "" }
    backend.job = vim.fn.jobstart(argv, {
        cwd = cwd,
        env = vim.fn.environ(),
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
    check(backend.job > 0, "backend process started", { argv = argv })
    active_backends[#active_backends + 1] = backend
    return backend
end

---@param backend ProgressE2EBackend
---@param message table
local function send(backend, message)
    check(vim.fn.chansend(backend.job, vim.json.encode(message) .. "\n") > 0, "send " .. tostring(message.type))
end

---@param backend ProgressE2EBackend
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
    end, 50)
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

---@param backend ProgressE2EBackend
local function stop_backend(backend)
    if backend.job and backend.job > 0 then
        pcall(vim.fn.chanclose, backend.job, "stdin")
        pcall(vim.fn.jobstop, backend.job)
        pcall(vim.fn.jobwait, { backend.job }, 5000)
        backend.job = 0
    end
end

local prompt_seq = 0

---@param backend ProgressE2EBackend
---@param message string
local function prompt_and_settle(backend, message)
    prompt_seq = prompt_seq + 1
    local since = #backend.events
    send(backend, { id = "progress-prompt-" .. prompt_seq, type = "prompt", message = message })
    local settled = wait_event(backend, function(ev)
        return ev.type == "agent_settled" and ev._n > since
    end, 120000, "agent_settled")
    check(settled ~= nil, "the scripted run settles", { message = message, stderr = backend.stderr })
end

---@param backend ProgressE2EBackend
---@param label string
local function check_clean_stderr(backend, label)
    check(
        backend.stderr:find("Failed to load extension", 1, true) == nil,
        label .. ": stderr carries no extension load error",
        { stderr = backend.stderr }
    )
    check(
        backend.stderr:find("conflicts with", 1, true) == nil,
        label .. ": stderr carries no tool conflict",
        { stderr = backend.stderr }
    )
end

---The contract argv for the standalone groups: fake provider, isolated cwd,
---no stock extensions/skills/templates/context files, explicit extension list.
---@param extensions string[]
---@return string[]
local function rpc_argv(extensions)
    local argv = {
        "pi",
        "--mode",
        "rpc",
        "--no-extensions",
        "--no-skills",
        "--no-prompt-templates",
        "--no-context-files",
        "--provider",
        PROVIDER,
        "--model",
        MODEL_ID,
        "--offline",
    }
    for _, extension in ipairs(extensions) do
        argv[#argv + 1] = "--extension"
        argv[#argv + 1] = extension
    end
    return argv
end

---@param name string
---@param port integer
---@return string agent_dir
---@return string cwd
local function prepare_scenario(name, port)
    local root = RUN_ROOT .. "/" .. name
    local agent_dir = root .. "/agent"
    local cwd = root .. "/cwd"
    vim.fn.mkdir(agent_dir, "p")
    vim.fn.mkdir(cwd, "p")
    write_agent_dir(agent_dir, port)
    vim.env.PI_CODING_AGENT_DIR = agent_dir
    vim.env.PI_OFFLINE = "1"
    return agent_dir, cwd
end

---@return integer mark index of the first request this scenario produces
local function begin_requests()
    provider.turn = 0
    return #provider.requests
end

---@param mark integer
---@return table[]
local function requests_since(mark)
    local out = {}
    for index = mark + 1, #provider.requests do
        out[#out + 1] = provider.requests[index]
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Wire helpers
-- ---------------------------------------------------------------------------

---@param message table
---@return string
local function message_text(message)
    local content = message.content
    if type(content) == "string" then
        return content
    end
    if type(content) == "table" then
        local parts = {}
        for _, block in ipairs(content) do
            if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
                parts[#parts + 1] = block.text
            end
        end
        return table.concat(parts, "\n")
    end
    return ""
end

---@param message table
---@return boolean
local function is_system_message(message)
    return message.role == "system" or message.role == "developer"
end

---@class ProgressE2ESystemMessage
---@field index integer 1-based position in `request.messages`
---@field role string
---@field text string
---@field content any raw content for byte-level deep-equal comparison

---@param request table
---@return ProgressE2ESystemMessage[]
local function system_messages(request)
    local messages = request.messages
    check(type(messages) == "table", "the request carries messages", { keys = vim.tbl_keys(request) })
    local out = {}
    for index, message in ipairs(messages) do
        if is_system_message(message) then
            out[#out + 1] = {
                index = index,
                role = message.role,
                text = message_text(message),
                content = message.content,
            }
        end
    end
    return out
end

---@param request table
---@return string
local function system_text(request)
    local systems = system_messages(request)
    check(#systems >= 1, "the request carries a system message", { messages = request.messages })
    local texts = {}
    for _, system in ipairs(systems) do
        texts[#texts + 1] = system.text
    end
    return table.concat(texts, "\n")
end

---@param request table
---@return table[]
local function nonsystem_messages(request)
    local out = {}
    for _, message in ipairs(request.messages or {}) do
        if not is_system_message(message) then
            out[#out + 1] = message
        end
    end
    return out
end

---@class ProgressE2EReminder
---@field index integer 1-based position in `request.messages`
---@field message table

---@param request table
---@return ProgressE2EReminder[]
local function reminder_messages(request)
    local out = {}
    for index, message in ipairs(request.messages or {}) do
        if message.role == "user" and message_text(message):find(REMINDER_MARKER, 1, true) then
            out[#out + 1] = { index = index, message = message }
        end
    end
    return out
end

---@param request table
---@return boolean
local function has_reminder(request)
    return #reminder_messages(request) > 0
end

---@param reqs table[]
---@return integer[]
local function reminder_turns(reqs)
    local out = {}
    for index, request in ipairs(reqs) do
        if has_reminder(request) then
            out[#out + 1] = index
        end
    end
    return out
end

---@param shorter table[]
---@param longer table[]
---@param label string
local function check_prefix(shorter, longer, label)
    check(#shorter <= #longer, label .. ": the shorter list is no longer than the longer one", {
        shorter = #shorter,
        longer = #longer,
    })
    for index = 1, #shorter do
        check(vim.deep_equal(shorter[index], longer[index]), label .. ": message " .. index .. " is deep-equal", {
            index = index,
            shorter = shorter[index],
            longer = longer[index],
        })
    end
end

---@param earlier table
---@param later table
---@param label string
local function check_same_systems(earlier, later, label)
    local a = system_messages(earlier)
    local b = system_messages(later)
    check(#a == #b, label .. ": same system message count", { earlier = #a, later = #b })
    for index = 1, #a do
        check(
            a[index].index == b[index].index,
            label .. ": system message " .. index .. " is at the same index",
            { earlier = a[index].index, later = b[index].index }
        )
        check(
            vim.deep_equal(a[index].content, b[index].content),
            label .. ": system message " .. index .. " content is byte-identical",
            { earlier_index = a[index].index, later_index = b[index].index }
        )
    end
end

---@param request table
---@return table?
local function todo_note_message(request)
    for _, message in ipairs(request.messages or {}) do
        if not is_system_message(message) then
            local role = message.role
            local text = message_text(message)
            if role == "user" and text:match("^%s*%[todo%]") then
                return message
            end
        end
    end
    return nil
end

---@param request table
---@param label string
---@return ProgressE2EReminder
local function check_tail_reminder(request, label)
    local reminders = reminder_messages(request)
    check(#reminders == 1, label .. ": request carries exactly one reminder", {
        count = #reminders,
        messages = request.messages,
    })
    local reminder = reminders[1]
    check(reminder.index == #request.messages, label .. ": reminder is the LAST message", {
        index = reminder.index,
        total = #request.messages,
    })
    check(reminder.message.role == "user", label .. ": reminder role is user", { role = reminder.message.role })
    check(
        message_text(reminder.message) == PROGRESS_REMINDER,
        label .. ": reminder content is exactly PROGRESS_REMINDER",
        { got = message_text(reminder.message), want = PROGRESS_REMINDER }
    )
    for _, keyword in ipairs(REMINDER_KEYWORDS) do
        check(
            message_text(reminder.message):find(keyword, 1, true) ~= nil,
            label .. ": reminder carries keyword " .. keyword,
            { keyword = keyword, content = message_text(reminder.message) }
        )
    end
    return reminder
end

-- ---------------------------------------------------------------------------
-- Session JSONL (the persisted ground truth)
-- ---------------------------------------------------------------------------

---@param root string
---@return string[]
local function find_jsonl(root)
    local out = {}
    local function walk(dir)
        local handle = uv.fs_scandir(dir)
        if not handle then
            return
        end
        while true do
            local name, kind = uv.fs_scandir_next(handle)
            if not name then
                break
            end
            local full = dir .. "/" .. name
            if kind == "directory" then
                walk(full)
            elseif name:match("%.jsonl$") then
                out[#out + 1] = full
            end
        end
    end
    walk(root)
    table.sort(out)
    return out
end

---@param agent_dir string
---@return string raw concatenated JSONL text
local function session_raw_text(agent_dir)
    local parts = {}
    for _, path in ipairs(find_jsonl(agent_dir)) do
        parts[#parts + 1] = read_file(path) or ""
    end
    return table.concat(parts, "\n")
end

---@param agent_dir string
---@return table[]
local function session_entries(agent_dir)
    local entries = {}
    for _, path in ipairs(find_jsonl(agent_dir)) do
        local text = read_file(path) or ""
        for line in text:gmatch("[^\n]+") do
            local ok, decoded = pcall(vim.json.decode, line)
            if ok and type(decoded) == "table" then
                entries[#entries + 1] = decoded
            end
        end
    end
    return entries
end

---@param entries table[]
---@return table
local function first_system_message(entries)
    for _, entry in ipairs(entries) do
        if entry.type == "message" and type(entry.message) == "table" and entry.message.role == "system" then
            return entry.message
        end
    end
    check(false, "the transcript holds a system message", { entries = #entries })
    return {}
end

---@param agent_dir string
---@param label string
local function check_no_reminder_on_disk(agent_dir, label)
    local raw = session_raw_text(agent_dir)
    check(
        raw:find(REMINDER_MARKER, 1, true) == nil,
        label .. ": session JSONL contains no [progress] marker (reminder is transient)",
        { files = find_jsonl(agent_dir) }
    )
    check(
        raw:find(PROGRESS_REMINDER, 1, true) == nil,
        label .. ": session JSONL contains no PROGRESS_REMINDER text",
        { files = find_jsonl(agent_dir) }
    )
end

---@param agent_dir string
---@param label string
local function check_guideline_in_jsonl_sections(agent_dir, label)
    local entries = session_entries(agent_dir)
    local system = first_system_message(entries)
    local sections_blob = vim.json.encode(system.sections or {})
    for _, keyword in ipairs(GUIDELINE_KEYWORDS) do
        check(
            sections_blob:find(keyword, 1, true) ~= nil,
            label .. ": JSONL system sections carry guideline keyword " .. keyword,
            { keyword = keyword, sections = sections_blob }
        )
    end
end

-- ---------------------------------------------------------------------------
-- Group helpers
-- ---------------------------------------------------------------------------

---@param argv string[]
---@return string[] basenames of the `--extension` values in argv order
local function extension_basenames(argv)
    local out = {}
    for index = 1, #argv do
        if argv[index] == "--extension" and type(argv[index + 1]) == "string" then
            out[#out + 1] = vim.fn.fnamemodify(argv[index + 1], ":t")
        end
    end
    return out
end

local function cleanup_backend_list()
    for _, backend in ipairs(active_backends) do
        stop_backend(backend)
    end
end

-- ---------------------------------------------------------------------------
-- Scenarios
-- ---------------------------------------------------------------------------

---@param port integer
local function group_a(port)
    provider.script = function(turn)
        return text_response("ack " .. tostring(turn))
    end
    local mark = begin_requests()
    local agent_dir, cwd = prepare_scenario("a", port)
    local backend = start_backend(rpc_argv({ PROGRESS_EXTENSION }), cwd)
    for _, prompt in ipairs({ "first prompt", "second prompt", "third prompt" }) do
        prompt_and_settle(backend, prompt)
    end
    local reqs = requests_since(mark)
    check(#reqs == 3, "A: three user prompts produced exactly three provider requests", { count = #reqs })

    local first_system_text = nil
    for index, request in ipairs(reqs) do
        local systems = system_messages(request)
        check(#systems == 1, ("A: request %d carries exactly one system message"):format(index), {
            count = #systems,
            indexes = vim.tbl_map(function(s)
                return s.index
            end, systems),
        })
        check(
            systems[1].index == 1 and systems[1].role == "system",
            ("A: request %d has its single system message at index 1"):format(index),
            { index = systems[1].index, role = systems[1].role }
        )
        for _, keyword in ipairs(GUIDELINE_KEYWORDS) do
            check(
                systems[1].text:find(keyword, 1, true) ~= nil,
                ("A: request %d system message carries guideline keyword %s"):format(index, keyword),
                { keyword = keyword }
            )
        end
        local _, guidelineOccurrences = systems[1].text:gsub("collapsed summary of consecutive tool calls", "")
        check(
            guidelineOccurrences == 1,
            ("A: request %d carries the guideline exactly once (no duplicate bullet)"):format(index),
            { count = guidelineOccurrences }
        )
        if first_system_text == nil then
            first_system_text = systems[1].text
        else
            check(
                systems[1].text == first_system_text,
                ("A: request %d system message is byte-identical to request 1"):format(index),
                { first_len = #first_system_text, current_len = #systems[1].text }
            )
        end
    end
    check(
        session_raw_text(agent_dir):find(REMINDER_MARKER, 1, true) == nil,
        "A: plain-text prompts never produce a reminder in the session JSONL"
    )
    stop_backend(backend)
    check_clean_stderr(backend, "A")
    step("A: 3 prompts -> 1 byte-identical system message with guideline keywords, no mid system")
end

---@param port integer
local function group_b1(port)
    local mark = begin_requests()
    provider.script = function(turn)
        if turn <= 5 then
            return bash_tool_call_response()
        end
        if turn == 6 then
            return text_and_tool_call_response(
                "Progress update: five steps done; continuing.",
                "bash",
                { command = "true" },
                next_call_id()
            )
        end
        if turn <= 10 then
            return bash_tool_call_response()
        end
        if turn == 11 then
            return text_response("all done")
        end
        return text_response("unexpected turn " .. tostring(turn))
    end
    local agent_dir, cwd = prepare_scenario("b1", port)
    local backend = start_backend(rpc_argv({ PROGRESS_EXTENSION }), cwd)
    prompt_and_settle(backend, "keep working")
    local reqs = requests_since(mark)
    check(#reqs == 11, "B1: the run produced exactly 11 provider requests", { count = #reqs })

    for index = 1, 5 do
        check(not has_reminder(reqs[index]), ("B1: request %d carries no reminder"):format(index), {
            messages = reqs[index].messages,
        })
    end
    check_tail_reminder(reqs[6], "B1 request 6")
    -- The reminder request preserves the previous request's non-system prefix,
    -- appends the new turn's messages, and puts the reminder at the tail.
    local prev_ns = nonsystem_messages(reqs[5])
    local cur_ns = nonsystem_messages(reqs[6])
    local cur_without_tail = {}
    for index = 1, #cur_ns - 1 do
        cur_without_tail[index] = cur_ns[index]
    end
    check_prefix(prev_ns, cur_without_tail, "B1 request 6")
    check(
        #cur_without_tail > #prev_ns,
        "B1: request 6 appends the new turn's messages before the reminder",
        { previous = #prev_ns, current = #cur_without_tail }
    )
    check_same_systems(reqs[5], reqs[6], "B1 request 6")

    for index = 7, 10 do
        check(
            not has_reminder(reqs[index]),
            ("B1: request %d carries no reminder (visible text reset)"):format(index),
            {
                messages = reqs[index].messages,
            }
        )
    end
    check_tail_reminder(reqs[11], "B1 request 11")

    local turns = reminder_turns(reqs)
    check(
        #turns == 2 and turns[1] == 6 and turns[2] == 11,
        "B1: reminder requests are exactly 6 and 11",
        { turns = turns }
    )
    check_no_reminder_on_disk(agent_dir, "B1")
    check_guideline_in_jsonl_sections(agent_dir, "B1")
    stop_backend(backend)
    check_clean_stderr(backend, "B1")
    step("B1: 5-call trigger at 6, visible-text reset, second trigger at 11, transient on disk")
end

---@param port integer
local function group_b2(port)
    local mark = begin_requests()
    provider.script = function(turn)
        if turn <= 20 then
            return bash_tool_call_response()
        end
        if turn == 21 then
            return text_response("done")
        end
        return text_response("unexpected turn " .. tostring(turn))
    end
    local agent_dir, cwd = prepare_scenario("b2", port)
    local backend = start_backend(rpc_argv({ PROGRESS_EXTENSION }), cwd)
    prompt_and_settle(backend, "keep working forever")
    local reqs = requests_since(mark)
    check(#reqs == 21, "B2: the run produced exactly 21 provider requests", { count = #reqs })

    local turns = reminder_turns(reqs)
    check(
        #turns == 3 and turns[1] == 6 and turns[2] == 11 and turns[3] == 16,
        "B2: reminders land exactly on requests 6, 11 and 16 (cap 3)",
        { turns = turns }
    )
    for _, turn in ipairs({ 6, 11, 16 }) do
        check_tail_reminder(reqs[turn], ("B2 request %d"):format(turn))
    end
    for _, turn in ipairs({ 17, 18, 19, 20, 21 }) do
        check(not has_reminder(reqs[turn]), ("B2: request %d carries no reminder after the cap"):format(turn), {
            messages = reqs[turn].messages,
        })
    end
    check_no_reminder_on_disk(agent_dir, "B2")
    stop_backend(backend)
    check_clean_stderr(backend, "B2")
    step("B2: consecutive reminders capped at 3 (6, 11, 16), none on 17..21")
end

local MID_PATCH_EXTENSION_SOURCE = [[
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
let runs = 0;
export default function (pi: ExtensionAPI): void {
	pi.on("before_agent_start", (event) => {
		runs += 1;
		if (runs === 2) {
			event.systemPromptOptions.sections.midtest = "MID_SYSTEM_PATCH";
		}
	});
}
]]

---@param port integer
local function group_c(port)
    local mid_extension = RUN_ROOT .. "/mid_patch_ext.ts"
    write_file(mid_extension, MID_PATCH_EXTENSION_SOURCE)

    local mark = begin_requests()
    provider.script = function(turn)
        if turn == 1 then
            return text_response("first reply")
        end
        if turn <= 6 then
            return bash_tool_call_response()
        end
        if turn == 7 then
            return text_response("done")
        end
        return text_response("unexpected turn " .. tostring(turn))
    end
    local agent_dir, cwd = prepare_scenario("c", port)
    local backend = start_backend(rpc_argv({ PROGRESS_EXTENSION, mid_extension }), cwd)
    prompt_and_settle(backend, "start the session")
    prompt_and_settle(backend, "second request with mid-conversation system patch")
    local reqs = requests_since(mark)
    check(#reqs == 7, "C: two prompts produced exactly 7 provider requests", { count = #reqs })

    for index = 2, 6 do
        check(not has_reminder(reqs[index]), ("C: request %d carries no reminder"):format(index), {
            messages = reqs[index].messages,
        })
    end
    check_tail_reminder(reqs[7], "C request 7")

    -- System messages are preserved byte-for-byte from R6 to R7, including the
    -- mid-conversation system patch created by the second before_agent_start.
    check_same_systems(reqs[6], reqs[7], "C R6 vs R7")
    local systems6 = system_messages(reqs[6])
    local systems7 = system_messages(reqs[7])
    check(#systems6 >= 2, "C: R6 carries a second (mid-conversation) system message", {
        systems = #systems6,
    })
    check(#systems7 >= 2, "C: R7 carries a second (mid-conversation) system message", {
        systems = #systems7,
    })
    local has_mid6, has_mid7 = false, false
    for index = 2, #systems6 do
        if systems6[index].text:find("MID_SYSTEM_PATCH", 1, true) then
            has_mid6 = true
        end
    end
    for index = 2, #systems7 do
        if systems7[index].text:find("MID_SYSTEM_PATCH", 1, true) then
            has_mid7 = true
        end
    end
    check(has_mid6, "C: R6's mid-conversation system message carries MID_SYSTEM_PATCH", {
        system_count = #systems6,
    })
    check(has_mid7, "C: R7's mid-conversation system message carries MID_SYSTEM_PATCH", {
        system_count = #systems7,
    })
    check(
        systems6[1].content == systems7[1].content,
        "C: the leading system message is byte-identical between R6 and R7"
    )

    -- Non-system prefix: R6's list is a deep-equal prefix of R7's; the extra
    -- messages are the new turn's assistant/toolResult plus the tail reminder.
    local ns6 = nonsystem_messages(reqs[6])
    local ns7 = nonsystem_messages(reqs[7])
    check_prefix(ns6, ns7, "C R6 vs R7")
    local last7 = ns7[#ns7]
    check(
        last7.role == "user" and message_text(last7) == PROGRESS_REMINDER,
        "C: R7's final message is PROGRESS_REMINDER",
        {
            role = last7.role,
            content = message_text(last7),
        }
    )
    for index = #ns6 + 1, #ns7 - 1 do
        check(
            ns7[index].role == "assistant" or ns7[index].role == "tool" or ns7[index].role == "toolResult",
            "C: messages between R6's prefix and the reminder are only the new turn's assistant/tool messages",
            { index = index, role = ns7[index].role }
        )
    end
    check_no_reminder_on_disk(agent_dir, "C")
    stop_backend(backend)
    check_clean_stderr(backend, "C")
    step("C: R6/R7 system messages identical incl. MID_SYSTEM_PATCH, non-system prefix + tail reminder")
end

---@param port integer
local function group_d(port)
    -- The real default todo extension is active. Its `context` hook pushes a
    -- synthetic `[todo] ...` user message at the tail of every request once the
    -- list is non-empty; that note must not reset the counting window.
    local mark = begin_requests()
    provider.script = function(turn)
        if turn == 1 then
            return tool_call_response("todo_write", {
                todos = {
                    { content = "Do the work", status = "in_progress", activeForm = "Doing the work" },
                    { content = "Report back", status = "pending" },
                },
            }, next_call_id())
        end
        if turn <= 5 then
            return bash_tool_call_response()
        end
        if turn == 6 then
            return text_response("all done")
        end
        return text_response("unexpected turn " .. tostring(turn))
    end
    local todo_file = RUN_ROOT .. "/todo-enabled.json"
    write_file(todo_file, '{"enabled":true,"remind_after_turns":3,"max_items":20}')
    local previous_todo_file = vim.env.PI_NVIM_TODO_FILE
    vim.env.PI_NVIM_TODO_FILE = todo_file
    local agent_dir, cwd = prepare_scenario("d", port)
    local backend = start_backend(rpc_argv({ PROGRESS_EXTENSION, TODO_EXTENSION }), cwd)
    prompt_and_settle(backend, "work through the todo list")
    vim.env.PI_NVIM_TODO_FILE = previous_todo_file
    local reqs = requests_since(mark)
    check(#reqs == 6, "D: the run produced exactly 6 provider requests", { count = #reqs })

    local saw_todo_note_requests = 0
    for index = 2, 6 do
        if todo_note_message(reqs[index]) ~= nil then
            saw_todo_note_requests = saw_todo_note_requests + 1
        end
    end
    check(
        saw_todo_note_requests == 5,
        "D: requests 2..6 carry the synthetic [todo] user note",
        { count = saw_todo_note_requests, reqs = #reqs }
    )
    for index = 1, 5 do
        check(not has_reminder(reqs[index]), ("D: request %d carries no reminder"):format(index), {
            messages = reqs[index].messages,
        })
    end
    check_tail_reminder(reqs[6], "D request 6")
    local messages6 = reqs[6].messages
    check(
        #messages6 >= 2 and todo_note_message({ messages = { messages6[#messages6 - 1] } }) ~= nil,
        "D: the [todo] note sits immediately before the tail reminder",
        {
            last = messages6[#messages6].role,
            second_last = messages6[#messages6 - 1] and {
                role = messages6[#messages6 - 1].role,
                text = message_text(messages6[#messages6 - 1]):sub(1, 80),
            },
        }
    )
    check_same_systems(reqs[5], reqs[6], "D request 6")
    check_no_reminder_on_disk(agent_dir, "D")
    check_guideline_in_jsonl_sections(agent_dir, "D")
    stop_backend(backend)
    check_clean_stderr(backend, "D")
    step("D: real todo extension's [todo] note is ignored; reminder still fires at 5 calls")
end

---@param port integer
local function group_p(port)
    require("pi.config").setup({})
    local Cli = require("pi.cli")
    local title_file = RUN_ROOT .. "/title-disabled.json"
    write_file(title_file, '{"enabled":false}')
    vim.env.PI_NVIM_TITLE_FILE = title_file

    local argv = Cli.command({
        extra_args = {
            "--provider",
            PROVIDER,
            "--model",
            MODEL_ID,
            "--offline",
            "--no-extensions",
            "--no-skills",
            "--no-prompt-templates",
            "--no-context-files",
        },
    })
    local names = extension_basenames(argv)
    local expected = {
        "tree.ts",
        "bg-tasks.ts",
        "search-tools.ts",
        "parallel-tools.ts",
        "progress-updates.ts",
        "vision.ts",
        "title.ts",
        "scoped-models.ts",
        "todo.ts",
        "goal.ts",
        "ask.ts",
        "subagent.ts",
        "compaction.ts",
    }
    check(
        #names == #expected,
        "P: production argv carries the expected number of extensions",
        { got = names, want = expected }
    )
    for index, name in ipairs(expected) do
        check(
            names[index] == name,
            ("P: extension %d in the production argv is %s"):format(index, name),
            { got = names[index], want = name, all = names }
        )
    end
    local position = {}
    for index, name in ipairs(names) do
        position[name] = index
    end
    for _, structured in ipairs({ "search-tools.ts", "parallel-tools.ts", "progress-updates.ts" }) do
        for _, forced in ipairs({ "vision.ts", "todo.ts", "subagent.ts" }) do
            check(
                position[structured] < position[forced],
                ("P: %s is injected before %s"):format(structured, forced),
                { structured = position[structured], forced = position[forced] }
            )
        end
    end

    local mark = begin_requests()
    provider.script = function()
        return text_response("production argv ok")
    end
    local agent_dir, cwd = prepare_scenario("p", port)
    local backend = start_backend(argv, cwd)
    prompt_and_settle(backend, "production argv prompt")
    local reqs = requests_since(mark)
    check(#reqs == 1, "P: one prompt produced exactly one provider request", { count = #reqs })
    local text = system_text(reqs[1])
    local markers = {
        { "progress keyword: collapsed summary", "collapsed summary of consecutive tool calls" },
        { "progress keyword: one-sentence update", "one-sentence progress update" },
        { "progress keyword: never end turn", "never end your turn to wait" },
        { "search rule", "Do NOT use this tool to search or read files" },
        { "parallel guideline", "issue them together in one assistant message" },
        { "todo note", "todo_write tool for tracking progress" },
        { "subagent note", "may spawn subagents" },
    }
    for _, marker in ipairs(markers) do
        check(
            text:find(marker[2], 1, true) ~= nil,
            "P: production system prompt carries the " .. marker[1],
            { marker = marker[2] }
        )
    end
    stop_backend(backend)
    check_clean_stderr(backend, "P")
    step("P: production argv order + all 5 prompt sources land in the first request")
end

-- ---------------------------------------------------------------------------

local function cleanup()
    cleanup_backend_list()
    if provider.server then
        pcall(provider.server.close, provider.server)
        provider.server = nil
    end
    pcall(vim.fn.delete, RUN_ROOT, "rf")
end

local function main()
    if not deps.require_executable("pi", "pi binary not found in PATH (required for this e2e)") then
        return
    end
    vim.fn.mkdir(RUN_ROOT, "p")
    -- Hermetic: never inherit the developer's editor state.
    for name, _ in pairs(vim.fn.environ()) do
        if name:match("^PI_NVIM_") then
            vim.env[name] = nil
        end
    end
    vim.env.PI_OFFLINE = "1"

    start_provider(function()
        return text_response("hello")
    end)
    local addr = provider.server:getsockname()
    local port = type(addr) == "table" and addr.port or nil
    check(type(port) == "number" and port > 0, "fake provider did not bind a port", { addr = addr })
    check(vim.fn.filereadable(PROGRESS_EXTENSION) == 1, "the progress-updates extension exists", {
        path = PROGRESS_EXTENSION,
    })
    step(("fixtures ready, provider on 127.0.0.1:%d"):format(port))

    group_a(port)
    group_b1(port)
    group_b2(port)
    group_c(port)
    group_d(port)
    group_p(port)

    print(
        (
            "ALL progress-updates e2e cases passed (L1 guideline is byte-stable on the wire and in\n"
            .. "the JSONL sections; L2 reminder triggers at 5 calls, resets on visible text, caps\n"
            .. "at 3, stays transient on disk, ignores the todo extension's synthetic [todo] note,\n"
            .. "and preserves system messages + the cached prefix with a mid-conversation system\n"
            .. "patch; production argv order lands all prompt sources in the first request) in %.2fs"
        ):format((uv.hrtime() - run_started) / 1e9)
    )
    cleanup()
    vim.cmd("cq 0")
end

local ok, err = pcall(main)
if not ok then
    io.stderr:write("e2e progress_updates: " .. tostring(err) .. "\n")
    cleanup()
    vim.cmd("cq 1")
end
