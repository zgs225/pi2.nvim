-- Headless e2e: concurrent tool calls in ONE assistant message, on the WIRE and
-- in the plugin's chat buffer.
--
-- pi's backend executes the tool calls of one assistant message in PARALLEL by
-- default (since pi 0.58.0, `toolExecution = "parallel"`), yet the plugin had
-- never been driven with two overlapping tool lifecycles. This script pins the
-- contract described in `.agents/research/concurrency/DESIGN.md` §3 (backend
-- contract) and §7 L2 (fake-provider real-backend e2e):
--
--   W1  the wire carries TWO `tool_execution_start` events for one assistant
--       message, in SOURCE order: `call_a` (`bash sleep 0.6`), then `call_b`
--       (`bash sleep 0.1`)
--   W2  both starts arrive BEFORE any `tool_execution_end` — i.e. the two calls
--       are really overlapping, not merely adjacent (the backend preflights a
--       batch before either tool executes)
--   W3  the ends arrive in COMPLETION order: `call_b` first, then `call_a`
--       (the later-emitted, faster call finishes first — proof of real
--       overlap, not a coincidence of source ordering)
--   W4  the two `toolResult` messages arrive in SOURCE order (a, b) and only
--       after BOTH ends — pi's "N results, source order, at the end" rule
--   W5  `turn_end.toolResults` carries the same two results in SOURCE order
--       and lands after both ends
--   B1  the plugin history buffer shows TWO bash header rows, in EMISSION
--       order (a above b)
--   B2  a's own body (the rendered command) sits between a's header and b's
--       header — a's block is entirely above b's block
--   B3  b's body sits below b's header
--   B4  a's block region carries none of b's rows
--   B5  b's block region carries none of a's rows
--
-- Scenario 2 (same session, one more scripted turn) is the STREAMING case, and
-- the one the live-region anchoring in History is really about: two bash calls
-- whose output interleaves over ~4s / ~3s, so both tools emit
-- `tool_execution_update` while the other is still running:
--
--   U1  the two starts are in source order (a then b) and precede any end
--   U2  BOTH ids really report `tool_execution_update`, and the streams
--       INTERLEAVE — an update for a after one for b, and one for b after one
--       for a (a coincidence of source order cannot produce both)
--   U3  the ends still follow COMPLETION order (b before a: b is 1s shorter),
--       even though the updates were interleaved
--   U4  the `toolResult` messages are SOURCE order (a then b), after both ends
--   U5  a buffer snapshot taken while both calls are still streaming keeps each
--       block's live rows inside its own block (a's above b's header, b's below
--       it) — the live region may not eat or adopt a neighbour's rows
--   C1  after both end, the two NEW headers are in emission order (a above b)
--   C2  a's final output rows (A1..A8) all sit between a's header and b's
--       header
--   C3  b's final output rows (B1..B6) all sit below b's header
--   C4  each block's output is contiguous and in PRODUCTION order, each marker
--       exactly once — a deleted live region must leave no stale or duplicate
--       rows behind
--   C5  neither block's rows leak into the other
--
-- The provider is an OpenAI-compatible SSE server written in this script, bound
-- to 127.0.0.1: no account, no quota, no real model call. It answers one turn
-- with ONE assistant message containing two `tool_calls` (distinct `index`,
-- distinct id) and every later turn with plain text, so the conversation cannot
-- wander; each scenario gets its own scripted first turn.
-- `PI_CODING_AGENT_DIR` points the backend at a throwaway directory, so nothing
-- under `~/.pi/agent` is read or written. The plugin session (real `Rpc` +
-- real `Chat`) is driven exactly as a user would: `pi.show()` then a prompt.
--
-- The assertions are ORDER assertions with 10s+ poll windows, never tight
-- wall-clock bounds: a loaded CI runner delays events without reordering them.
-- The live snapshot (U5) is only asserted when it was taken before both ends;
-- if the reader is starved past B's end the same containment is still asserted
-- on the final state (C2/C3), so a loaded runner cannot flake the gate.
--
-- TODO(parallel-tools, DESIGN.md §7 L2 groups 3–4): the remaining fake-provider
-- scenarios are deliberately NOT here, because each needs a deterministic
-- property this fixture cannot give cheaply, and a flaky gate is worse than a
-- missing one. The L1 fixtures for the whole contract live in
-- `tests/parallel_tools_{render,attention,diff,quickfix,reload,wiring}_spec.lua`;
-- specifically:
--   3. two `subagent` calls (or two `extension_ui_request select` payloads) to
--      prove the attention queue serializes the modal — the extension's own
--      dispatch path is covered there (`parallel_tools_attention_spec.lua`);
--   4. two `edit` calls in one turn for the preflight-permission serialization
--      plus merged reload — the permission gate is the backend's serial preflight
--      and the reload coalescing rule (§5.4) is decided in L1
--      (`parallel_tools_quickfix_spec.lua`, `parallel_tools_reload_spec.lua`)
--      where the clock is fake.
--
-- Needs the pi binary only (fake provider, no account) — CI-safe:
--
--   make e2e-parallel-tools
--   (nvim --headless -u tests/minimal_init.lua -l scripts/e2e/parallel_tools.lua)
--
-- Exit codes are the `tests/e2e_deps.lua` protocol: 0 pass, 1 assertion failure,
-- 2 missing prerequisite under `PI_E2E_REQUIRE_DEPS=1`, 3 skipped locally.

local deps = require("e2e_deps")

local uv = vim.uv

local PLUGIN_ROOT = vim.fn.fnamemodify(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"), ":h:h:h")
local RUN_ROOT = vim.fn.tempname() .. "-parallel-tools"

local PROVIDER = "e2esys"
local MODEL_ID = "e2e-model"

-- The two calls ride ONE assistant message. Distinct commands so each block's
-- body is identifiable in the buffer, and a 6x duration gap so the completion
-- order is a property of the fixture rather than of scheduler luck.
local CALL_A = { id = "call_a", name = "bash", args = { command = "sleep 0.6" } }
local CALL_B = { id = "call_b", name = "bash", args = { command = "sleep 0.1" } }
local SLEEP_A = "sleep 0.6"
local SLEEP_B = "sleep 0.1"

-- Scenario 2's pair: both stream numbered lines, 0.5s apart, so the extension's
-- 500ms live-tail tick really reports `tool_execution_update` for BOTH ids while
-- the other is still running. Totals differ by 1s (4.0s vs 3.0s), so the end
-- order is the fixture's, not the scheduler's. The emitted text never appears in
-- the command line (`A%d`), so a buffer row matching `A3` can only be OUTPUT.
---@param prefix string
---@param count integer
---@param gap string
---@return string
local function stream_command(prefix, count, gap)
    local indexes = {}
    for index = 1, count do
        indexes[#indexes + 1] = tostring(index)
    end
    return ("for i in %s; do printf '%s%%d\\n' $i; sleep %s; done"):format(table.concat(indexes, " "), prefix, gap)
end

local STREAM_A_COUNT = 8
local STREAM_B_COUNT = 6
local CALL_STREAM_A = {
    id = "call_stream_a",
    name = "bash",
    args = { command = stream_command("A", STREAM_A_COUNT, "0.5") },
}
local CALL_STREAM_B = {
    id = "call_stream_b",
    name = "bash",
    args = { command = stream_command("B", STREAM_B_COUNT, "0.5") },
}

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

--- A final usage-only chunk, the shape `stream_options.include_usage` produces.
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

--- Every answer after the first is plain assistant text: no further tool call is
--- issued, so the run settles instead of looping.
---@param text string
---@return string
local function text_response(text)
    return sse_headers()
        .. sse_chunk(vim.json.encode({ role = "assistant", content = text }))
        .. sse_chunk("{}", "stop")
        .. sse_usage_chunk(100)
        .. "data: [DONE]\n\n"
end

---@class ParallelToolsE2ECall
---@field id string the `toolCallId` the backend will report for this call
---@field name string the tool name
---@field args table the tool arguments (sent as a JSON *string*, as the OpenAI stream does)

--- A one-shot script: the NEXT provider request is answered with `first`, every
--- later one with plain text. Each scenario gets its own first turn, so the turn
--- counter never has to know how many requests the previous scenario made.
---@param first string
---@return fun(turn: integer): string
local function one_shot(first)
    local used = false
    return function()
        if not used then
            used = true
            return first
        end
        return text_response("done")
    end
end

--- ONE assistant message carrying `calls` tool calls, each on its own stream
--- `index` — the shape the chat-completions protocol uses for a parallel batch.
---@param calls ParallelToolsE2ECall[]
---@return string
local function tool_calls_response(calls)
    local chunks = { sse_headers(), sse_chunk('{"role":"assistant","content":""}') }
    for index, call in ipairs(calls) do
        chunks[#chunks + 1] = sse_chunk(
            ('{"tool_calls":[{"index":%d,"id":"%s","type":"function","function":{"name":"%s","arguments":%s}}]}'):format(
                index - 1,
                call.id,
                call.name,
                vim.json.encode(vim.json.encode(call.args))
            )
        )
    end
    chunks[#chunks + 1] = sse_chunk("{}", "tool_calls")
    chunks[#chunks + 1] = sse_usage_chunk(100)
    chunks[#chunks + 1] = "data: [DONE]\n\n"
    return table.concat(chunks)
end

---@class ParallelToolsE2EProvider
---@field server? uv.uv_tcp_t
---@field requests table[] decoded request bodies, in arrival order
---@field turn integer requests answered since the provider started
---@field script fun(turn: integer): string the SSE answer for a turn

---@type ParallelToolsE2EProvider
local provider = {
    requests = {},
    turn = 0,
    script = function()
        return text_response("done")
    end,
}

---@param script fun(turn: integer): string
---@return ParallelToolsE2EProvider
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
                local answer = provider.script(provider.turn)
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
                    },
                },
            },
        },
    }
    local f = assert(io.open(dir .. "/models.json", "w"))
    f:write(vim.json.encode(models))
    f:close()
    local s = assert(io.open(dir .. "/settings.json", "w"))
    s:write("{}")
    s:close()
end

-- ---------------------------------------------------------------------------
-- Wire helpers
-- ---------------------------------------------------------------------------

--- Positions (1-based event indexes) of every event matching `predicate`.
---@param events table[]
---@param predicate fun(ev: table): boolean
---@return integer[]
local function matching(events, predicate)
    local out = {}
    for index, ev in ipairs(events) do
        if type(ev) == "table" and predicate(ev) then
            out[#out + 1] = index
        end
    end
    return out
end

--- The `toolCallId` of each event at `positions`, as a plain list.
---@param events table[]
---@param positions integer[]
---@return string[]
local function ids_at(events, positions)
    local out = {}
    for _, position in ipairs(positions) do
        out[#out + 1] = tostring(events[position].toolCallId)
    end
    return out
end

---@param events table[]
---@param positions integer[]
---@return string
local function describe(events, positions)
    local parts = {}
    for _, position in ipairs(positions) do
        local ev = events[position]
        parts[#parts + 1] = ("%d:%s/%s"):format(position, tostring(ev.type), tostring(ev.toolCallId))
    end
    return table.concat(parts, " ")
end

--- A shallow copy of every event after `base` — one scenario's slice of the wire.
---@param events table[]
---@param base integer
---@return table[]
local function events_after(events, base)
    local out = {}
    for index = base + 1, #events do
        out[#out + 1] = events[index]
    end
    return out
end

--- Row numbers of the bash tool-block header rows (`▾ <icon> bash`).
---@param lines_list string[]
---@return integer[]
local function bash_headers(lines_list)
    local out = {}
    for row, line in ipairs(lines_list) do
        if line:match("^▾ ") and line:match("bash%s*$") then
            out[#out + 1] = row
        end
    end
    return out
end

---@class ParallelToolsE2EMarker
---@field row integer 1-based buffer row
---@field value integer the number that followed the prefix (`A3` -> 3)

--- Buffer rows whose trimmed text is exactly `<prefix><n>`: the streamed bash
--- output lines. The command line carries `A%d`, never `A3`, so a match can only
--- be the tool's OUTPUT.
---@param lines_list string[]
---@param prefix string
---@return ParallelToolsE2EMarker[]
local function marker_rows(lines_list, prefix)
    local pattern = "^%s*" .. prefix .. "(%d+)%s*$"
    local out = {}
    for row, line in ipairs(lines_list) do
        local value = line:match(pattern)
        if value ~= nil then
            out[#out + 1] = { row = row, value = tonumber(value) }
        end
    end
    return out
end

--- Every marker sits inside `[from, to]` (inclusive rows).
---@param markers ParallelToolsE2EMarker[]
---@param from integer
---@param to integer
---@param label string
---@param lines_list string[]
local function check_inside(markers, from, to, label, lines_list)
    for _, marker in ipairs(markers) do
        check(marker.row >= from and marker.row <= to, label, {
            row = marker.row,
            from = from,
            to = to,
            lines = lines_list,
        })
    end
end

--- The markers are `1..expected` in production order AND occupy consecutive
--- rows: one contiguous streamed output block, no stale live-region rows left
--- behind and no duplicated line.
---@param markers ParallelToolsE2EMarker[]
---@param expected integer
---@param label string
local function check_contiguous(markers, expected, label)
    check(#markers == expected, label .. ": every output line is present exactly once", {
        expected = expected,
        rows = vim.tbl_map(function(marker)
            return marker.row .. "=" .. marker.value
        end, markers),
    })
    for index, marker in ipairs(markers) do
        check(marker.value == index, label .. ": output lines are in production order", {
            index = index,
            value = marker.value,
            rows = vim.tbl_map(function(candidate)
                return candidate.row .. "=" .. candidate.value
            end, markers),
        })
        if index > 1 then
            check(marker.row == markers[index - 1].row + 1, label .. ": output lines are contiguous rows", {
                previous = markers[index - 1].row,
                current = marker.row,
            })
        end
    end
end

-- ---------------------------------------------------------------------------

--- The manager handler as it was before this script wrapped it (restored on
--- every exit path, including a failed assertion).
---@type (fun(sess: table, msg: table): any)?
local orig_handle_event = nil

---@return nil
local function cleanup()
    if orig_handle_event ~= nil then
        pcall(function()
            require("pi.sessions.manager").handle_event = orig_handle_event
        end)
        orig_handle_event = nil
    end
    pcall(function()
        local Prewarm = require("pi.prewarm")
        Prewarm._reset()
    end)
    pcall(function()
        require("pi.sessions.manager")._reset()
    end)
    if provider.server then
        pcall(provider.server.close, provider.server)
        provider.server = nil
    end
    pcall(vim.fn.chdir, PLUGIN_ROOT)
    pcall(vim.fn.delete, RUN_ROOT, "rf")
end

--- Find a buffer by filetype (the chat history buffer).
---@param ft string
---@return integer?
local function find_buf(ft)
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == ft then
            return buf
        end
    end
    return nil
end

local function main()
    if not deps.require_executable("pi", "pi binary not found in PATH (required for this e2e)") then
        return
    end

    local agent_dir = RUN_ROOT .. "/agent"
    local cwd = RUN_ROOT .. "/cwd"
    vim.fn.mkdir(cwd, "p")
    -- The child `pi --mode rpc` inherits this env; the plugin resolves its
    -- session/manifest paths from the same dir, so no real state is touched.
    vim.env.PI_CODING_AGENT_DIR = agent_dir
    vim.env.PI_OFFLINE = "1"
    -- The session's workspace IS the throwaway dir, so the backend's cwd holds
    -- no real project files.
    vim.fn.chdir(cwd)
    -- Never touch the user's draft / prompt-history files.
    pcall(function()
        require("pi.draft")._set_path(RUN_ROOT .. "/draft.txt")
        require("pi.prompt_history")._set_base_dir(RUN_ROOT .. "/history")
    end)

    start_provider(one_shot(tool_calls_response({ CALL_A, CALL_B })))
    local addr = provider.server:getsockname()
    local port = type(addr) == "table" and addr.port or nil
    check(type(port) == "number" and port > 0, "fake provider did not bind a port", { addr = addr })
    write_agent_dir(agent_dir, port)
    step(("fixtures ready, provider on 127.0.0.1:%d"):format(port))

    require("pi").setup({ title = { enabled = false }, assistant_render = "classic" })
    step("plugin setup (pi.setup)")

    require("pi").show({ layout = "side" })
    local bufs_ok = vim.wait(15000, function()
        return find_buf("pi-chat-history") ~= nil and find_buf("pi-chat-prompt") ~= nil
    end, 50)
    check(bufs_ok, "chat buffers (history + prompt) failed to appear within 15s")

    local session = require("pi.sessions.manager").get()
    check(session ~= nil, "no session was created by pi.show()")
    local rpc_up = vim.wait(15000, function()
        return session.rpc:is_running()
    end, 50)
    check(rpc_up, "RPC backend process failed to start within 15s")
    step("plugin session is live (real `pi --mode rpc`)")

    -- Pin the fake model on this session: the child booted against the isolated
    -- agent dir, whose models.json declares provider `e2esys`.
    local model_response = nil
    session.rpc:send({ type = "set_model", provider = PROVIDER, modelId = MODEL_ID }, function(res)
        model_response = res
    end)
    local pinned = vim.wait(30000, function()
        return model_response ~= nil
    end, 50)
    check(
        pinned and type(model_response) == "table" and model_response.success ~= false,
        "fake model could not be selected",
        { response = model_response }
    )
    step(("fake model %s/%s selected"):format(PROVIDER, MODEL_ID))

    -- Record the RAW event stream the backend emits: every event the manager
    -- dispatches, in stream order, before any plugin-side handling can reorder
    -- it (the manager never reorders — this is the wire).
    local Sessions = require("pi.sessions.manager")
    local events = {}
    local original = Sessions.handle_event
    orig_handle_event = original
    Sessions.handle_event = function(sess, msg)
        if sess == session then
            events[#events + 1] = vim.deepcopy(msg)
        end
        return original(sess, msg)
    end

    -- ------------------------------------------------------------------
    -- Scenario 1: two non-streaming calls (no output, so no updates).
    -- ------------------------------------------------------------------
    local history = session.chat._history
    local buf = history:buf()
    check(buf ~= nil and vim.api.nvim_buf_is_valid(buf), "the chat history buffer is valid", { buf = buf })
    ---@cast buf integer

    local requests_before = #provider.requests
    local wire1_base = #events
    session.chat._prompt:set_text("Run both tool calls.")
    session.chat:submit()
    step("scenario 1: prompt submitted")

    local settled1 = vim.wait(60000, function()
        for index = wire1_base + 1, #events do
            if events[index].type == "agent_settled" then
                return true
            end
        end
        return false
    end, 50)
    check(settled1, "scenario 1 did not settle within 60s", {
        events = #events,
        requests = #provider.requests - requests_before,
    })

    -- Let the scheduled UI handlers (history inserts, footers) drain.
    vim.wait(3000, function()
        return false
    end, 100)
    local wire1 = events_after(events, wire1_base)
    step(
        ("scenario 1 settled: %d wire events, %d provider request(s)"):format(
            #wire1,
            #provider.requests - requests_before
        )
    )

    -- ------------------------------------------------------------------
    -- W1/W2/W3: two starts in source order, both before any end, ends out of
    -- source order (the faster, later-emitted call finishes first).
    -- ------------------------------------------------------------------
    local starts = matching(wire1, function(ev)
        return ev.type == "tool_execution_start" and ev.toolName == "bash"
    end)
    check(#starts == 2, "W1 the wire carries exactly two bash tool_execution_start events", {
        starts = describe(wire1, starts),
    })
    check(
        wire1[starts[1]].toolCallId == CALL_A.id and wire1[starts[2]].toolCallId == CALL_B.id,
        "W1 the starts arrive in SOURCE order (a then b)",
        { starts = describe(wire1, starts) }
    )

    local ends = matching(wire1, function(ev)
        return ev.type == "tool_execution_end" and ev.toolName == "bash"
    end)
    check(
        #ends == 2,
        "W2 the wire carries exactly two bash tool_execution_end events",
        { ends = describe(wire1, ends) }
    )
    check(starts[2] < ends[1], "W2 both starts arrive BEFORE any end (the calls really overlap)", {
        starts = describe(wire1, starts),
        ends = describe(wire1, ends),
    })
    check(
        wire1[ends[1]].toolCallId == CALL_B.id and wire1[ends[2]].toolCallId == CALL_A.id,
        "W3 the ends arrive in COMPLETION order (b then a: the later-emitted, faster call finishes first)",
        { ends = describe(wire1, ends) }
    )
    step("W1-W3: overlap on the wire (starts a,b -> ends b,a)")

    -- ------------------------------------------------------------------
    -- W4/W5: toolResult messages and turn_end.toolResults in SOURCE order,
    -- after both ends.
    -- ------------------------------------------------------------------
    local results = matching(wire1, function(ev)
        return ev.type == "message_end" and type(ev.message) == "table" and ev.message.role == "toolResult"
    end)
    check(#results == 2, "W4 exactly two toolResult messages reach the wire", {
        results = describe(wire1, results),
    })
    check(
        wire1[results[1]].message.toolCallId == CALL_A.id and wire1[results[2]].message.toolCallId == CALL_B.id,
        "W4 the toolResult messages arrive in SOURCE order (a then b)",
        { results = describe(wire1, results) }
    )
    check(ends[2] < results[1], "W4 the toolResult messages arrive only AFTER both tools ended", {
        ends = describe(wire1, ends),
        results = describe(wire1, results),
    })

    local turn_ends = matching(wire1, function(ev)
        return ev.type == "turn_end"
    end)
    local turn_end_at = nil
    for _, position in ipairs(turn_ends) do
        local tool_results = wire1[position].toolResults
        if type(tool_results) == "table" and #tool_results == 2 then
            turn_end_at = position
            break
        end
    end
    check(turn_end_at ~= nil, "W5 turn_end carries the two toolResults", {
        turn_ends = describe(wire1, turn_ends),
    })
    ---@cast turn_end_at integer
    local turn_results = wire1[turn_end_at].toolResults
    check(
        turn_results[1].toolCallId == CALL_A.id and turn_results[2].toolCallId == CALL_B.id,
        "W5 turn_end.toolResults is in SOURCE order (a then b)",
        { ids = { turn_results[1].toolCallId, turn_results[2].toolCallId } }
    )
    check(ends[2] < turn_end_at, "W5 turn_end lands after both ends", {
        ends = describe(wire1, ends),
        turn_end = turn_end_at,
    })
    step("W4-W5: toolResults source-ordered after both ends (messages + turn_end)")

    -- ------------------------------------------------------------------
    -- B1-B5: the plugin's chat buffer: emission order, blocks contiguous.
    -- ------------------------------------------------------------------
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local headers = bash_headers(lines)
    check(#headers == 2, "B1 the history buffer has exactly two bash header rows", {
        headers = headers,
        lines = lines,
    })
    check(headers[1] < headers[2], "B1 the header rows appear in EMISSION order (a above b)", { headers = headers })

    ---@param needle string
    ---@return integer? row
    local function row_of(needle)
        for row, line in ipairs(lines) do
            if line:find(needle, 1, true) then
                return row
            end
        end
        return nil
    end

    local row_a = row_of(SLEEP_A)
    local row_b = row_of(SLEEP_B)
    check(row_a ~= nil, "B2 a's command row is rendered", { lines = lines })
    check(row_b ~= nil, "B3 b's command row is rendered", { lines = lines })
    ---@cast row_a integer
    ---@cast row_b integer
    check(
        row_a > headers[1] and row_a < headers[2],
        "B2 a's body sits between a's header and b's header (a's block ends above b)",
        { headers = headers, row_a = row_a }
    )
    check(row_b > headers[2], "B3 b's body sits below b's header", { headers = headers, row_b = row_b })

    for row = headers[1], headers[2] - 1 do
        check(
            not lines[row]:find(SLEEP_B, 1, true),
            "B4 a's block region carries none of b's rows (no interleaving)",
            { lines = lines, headers = headers, row = row }
        )
    end
    for row = headers[2], #lines do
        check(
            not lines[row]:find(SLEEP_A, 1, true),
            "B5 b's block region carries none of a's rows (no interleaving)",
            { lines = lines, headers = headers, row = row }
        )
    end

    print("[buffer 1] " .. (table.concat(lines, "\n[buffer 1] "):sub(1, 2000)))
    step("B1-B5: header order a->b, blocks contiguous, no interleaved rows")

    -- ------------------------------------------------------------------
    -- Scenario 2: two STREAMING calls whose live updates interleave.
    -- ------------------------------------------------------------------
    provider.script = one_shot(tool_calls_response({ CALL_STREAM_A, CALL_STREAM_B }))
    local requests_before2 = #provider.requests
    local wire2_base = #events
    session.chat._prompt:set_text("Stream both.")
    session.chat:submit()
    step("scenario 2: prompt submitted")

    -- Snapshot the buffer while BOTH calls are still streaming: the live-region
    -- path is what this scenario is for. The predicate also requires the LIVE
    -- ROWS to be visible, so the read cannot race the scheduled render. If a
    -- starved runner reads past B's end, the snapshot is still usable (the
    -- containment property is the same); `live_mid_flight` only decides the
    -- wording.
    local live_snapshot = nil
    local live_mid_flight = false
    vim.wait(20000, function()
        local updated = {}
        local ended = false
        for index = wire2_base + 1, #events do
            local ev = events[index]
            if ev.type == "tool_execution_update" and type(ev.toolCallId) == "string" then
                updated[ev.toolCallId] = true
            elseif ev.type == "tool_execution_end" and ev.toolName == "bash" then
                ended = true
            end
        end
        if not (updated[CALL_STREAM_A.id] and updated[CALL_STREAM_B.id]) then
            return false
        end
        local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        if #marker_rows(current, "A") == 0 or #marker_rows(current, "B") == 0 then
            return false
        end
        live_snapshot = current
        live_mid_flight = not ended
        return true
    end, 20)

    local settled2 = vim.wait(60000, function()
        for index = wire2_base + 1, #events do
            if events[index].type == "agent_settled" then
                return true
            end
        end
        return false
    end, 50)
    Sessions.handle_event = orig_handle_event
    orig_handle_event = nil
    check(settled2, "scenario 2 did not settle within 60s", {
        events = #events,
        requests = #provider.requests - requests_before2,
    })
    vim.wait(3000, function()
        return false
    end, 100)
    local wire2 = events_after(events, wire2_base)
    step(
        ("scenario 2 settled: %d wire events, %d provider request(s)"):format(
            #wire2,
            #provider.requests - requests_before2
        )
    )

    -- ------------------------------------------------------------------
    -- U1/U2/U3: the starts are in source order, BOTH update streams really
    -- interleave, and the ends still follow COMPLETION order.
    -- ------------------------------------------------------------------
    local started2 = matching(wire2, function(ev)
        return ev.type == "tool_execution_start" and ev.toolName == "bash"
    end)
    check(#started2 == 2, "U1 the wire carries exactly two bash starts", {
        starts = describe(wire2, started2),
    })
    check(
        wire2[started2[1]].toolCallId == CALL_STREAM_A.id and wire2[started2[2]].toolCallId == CALL_STREAM_B.id,
        "U1 the starts arrive in SOURCE order (stream a then stream b)",
        { starts = describe(wire2, started2) }
    )

    local updates = matching(wire2, function(ev)
        return ev.type == "tool_execution_update" and type(ev.toolCallId) == "string"
    end)
    local seen_ids = {}
    local a_after_b, b_after_a = false, false
    local update_count_a, update_count_b = 0, 0
    for _, position in ipairs(updates) do
        local id = wire2[position].toolCallId
        if id == CALL_STREAM_A.id then
            update_count_a = update_count_a + 1
        end
        if id == CALL_STREAM_B.id then
            update_count_b = update_count_b + 1
        end
        if id == CALL_STREAM_A.id and seen_ids[CALL_STREAM_B.id] then
            a_after_b = true
        end
        if id == CALL_STREAM_B.id and seen_ids[CALL_STREAM_A.id] then
            b_after_a = true
        end
        seen_ids[id] = true
    end
    check(
        seen_ids[CALL_STREAM_A.id] == true and seen_ids[CALL_STREAM_B.id] == true,
        "U2 BOTH calls report tool_execution_update events",
        { updates = describe(wire2, updates) }
    )
    check(a_after_b and b_after_a, "U2 the two update streams INTERLEAVE (a after b and b after a)", {
        a_after_b = a_after_b,
        b_after_a = b_after_a,
        updates = describe(wire2, updates),
    })

    local ends2 = matching(wire2, function(ev)
        return ev.type == "tool_execution_end" and ev.toolName == "bash"
    end)
    check(#ends2 == 2, "U3 the wire carries exactly two bash ends", { ends = describe(wire2, ends2) })
    check(started2[2] < ends2[1], "U3 both starts arrive BEFORE any end", {
        starts = describe(wire2, started2),
        ends = describe(wire2, ends2),
    })
    check(
        wire2[ends2[1]].toolCallId == CALL_STREAM_B.id and wire2[ends2[2]].toolCallId == CALL_STREAM_A.id,
        "U3 the ends still follow COMPLETION order (b, 3s, before a, 4s) despite interleaved updates",
        { ends = describe(wire2, ends2) }
    )
    step(
        ("U1-U3: %d interleaved live updates (a=%d, b=%d), ends in completion order"):format(
            #updates,
            update_count_a,
            update_count_b
        )
    )

    local results2 = matching(wire2, function(ev)
        return ev.type == "message_end" and type(ev.message) == "table" and ev.message.role == "toolResult"
    end)
    check(#results2 == 2, "U4 exactly two toolResult messages reach the wire", {
        results = describe(wire2, results2),
    })
    check(
        wire2[results2[1]].message.toolCallId == CALL_STREAM_A.id
            and wire2[results2[2]].message.toolCallId == CALL_STREAM_B.id,
        "U4 the toolResult messages are in SOURCE order (a then b)",
        { results = describe(wire2, results2) }
    )
    check(ends2[2] < results2[1], "U4 the toolResult messages arrive only AFTER both ends", {
        ends = describe(wire2, ends2),
        results = describe(wire2, results2),
    })
    step("U4: toolResults source-ordered after both ends")

    -- ------------------------------------------------------------------
    -- U5: while both calls streamed, each block's live rows stayed in its own
    -- block. If the snapshot was starved until after B's end, the same
    -- containment is asserted on the final state (C2/C3).
    -- ------------------------------------------------------------------
    if live_snapshot ~= nil then
        local snap_headers = bash_headers(live_snapshot)
        check(#snap_headers == 4, "U5 the live snapshot shows scenario 1's two blocks plus the two streaming ones", {
            headers = snap_headers,
            lines = live_snapshot,
        })
        check(snap_headers[3] < snap_headers[4], "U5 the streaming headers are in EMISSION order", {
            headers = snap_headers,
        })
        local snap_a = marker_rows(live_snapshot, "A")
        local snap_b = marker_rows(live_snapshot, "B")
        check_inside(
            snap_a,
            snap_headers[3] + 1,
            snap_headers[4] - 1,
            "U5 a's live rows stay above b's header (inside a's block)",
            live_snapshot
        )
        check_inside(
            snap_b,
            snap_headers[4] + 1,
            #live_snapshot,
            "U5 b's live rows stay below b's header (inside b's block)",
            live_snapshot
        )
        step(
            ("U5: live rows anchored in their own blocks (%s; a=%d rows, b=%d rows)"):format(
                live_mid_flight and "mid-flight" or "after b's end",
                #snap_a,
                #snap_b
            )
        )
    else
        print("[note] U5 live snapshot not taken (never saw both rows); C2/C3 assert the same containment")
        step("U5: live snapshot unavailable")
    end

    -- ------------------------------------------------------------------
    -- C1-C5: after both end, each streamed output lands in its own block,
    -- contiguous and in production order, with no stale live rows left behind.
    -- ------------------------------------------------------------------
    -- A finished block auto-collapses once its output is over the renderer's
    -- `output_visible` threshold, and a collapsed block shows `▸ … N lines` plus
    -- only its LAST row. Expand them the way <Tab> does before asserting the
    -- output: a fold must never be able to hide a misplaced, stale or duplicated
    -- row from this gate.
    history:set_blocks_expanded(true)
    vim.wait(500, function()
        return false
    end, 50)

    local lines2 = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local headers2 = bash_headers(lines2)
    check(#headers2 == 4, "C1 the history buffer now has four bash header rows (two per scenario)", {
        headers = headers2,
        lines = lines2,
    })
    check(headers2[3] < headers2[4], "C1 scenario 2's headers are in EMISSION order (a above b)", {
        headers = headers2,
    })

    local rows_a = marker_rows(lines2, "A")
    local rows_b = marker_rows(lines2, "B")
    check_inside(
        rows_a,
        headers2[3] + 1,
        headers2[4] - 1,
        "C2 a's output rows stay between a's header and b's header",
        lines2
    )
    check_inside(rows_b, headers2[4] + 1, #lines2, "C3 b's output rows stay below b's header", lines2)
    check_contiguous(rows_a, STREAM_A_COUNT, "C4 a")
    check_contiguous(rows_b, STREAM_B_COUNT, "C4 b")
    for row = headers2[3], headers2[4] - 1 do
        check(
            not lines2[row]:match("^%s*B%d+%s*$"),
            "C5 a's block region carries none of b's output rows",
            { lines = lines2, headers = headers2, row = row }
        )
    end
    for row = headers2[4], #lines2 do
        check(
            not lines2[row]:match("^%s*A%d+%s*$"),
            "C5 b's block region carries none of a's output rows",
            { lines = lines2, headers = headers2, row = row }
        )
    end

    print("[buffer 2] " .. (table.concat(lines2, "\n[buffer 2] "):sub(1, 2500)))
    step("C1-C5: streamed output contiguous and contained in each own block")

    print(
        (
            "ALL parallel-tools cases passed (one assistant message with two bash calls: the wire\n"
            .. "shows two starts before any end, ends in completion order b->a, and the toolResults\n"
            .. "source-ordered after both ends; the plugin buffer keeps a's block above b's with no\n"
            .. "interleaved rows; and with two STREAMING calls, both update streams interleave while\n"
            .. "each block's live and final output stays inside its own block, contiguous and\n"
            .. "complete) in %.2fs"
        ):format((uv.hrtime() - run_started) / 1e9)
    )
end

local ok, err = pcall(main)
if not ok then
    io.stderr:write("e2e parallel_tools: " .. tostring(err) .. "\n")
    cleanup()
    vim.cmd("cq 1")
end
cleanup()
vim.cmd("cq 0")
