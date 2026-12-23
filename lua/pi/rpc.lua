--- https://github.com/earendil-works/pi/blob/main/packages/coding-agent/src/modes/rpc/rpc-types.ts
---@alias pi.RpcEventType
---| "agent_start"
---| "agent_end"
---| "message_start"
---| "message_update"
---| "message_end"
---| "turn_start"
---| "turn_end"
---| "tool_execution_start"
---| "tool_execution_update"
---| "tool_execution_end"
---| "compaction_start"
---| "compaction_end"
---| "auto_compaction_start"
---| "auto_compaction_end"
---| "auto_retry_start"
---| "auto_retry_end"
---| "summarization_retry_scheduled"
---| "summarization_retry_attempt_start"
---| "summarization_retry_finished"
---| "agent_settled"
---| "extension_ui_request"
---| "extension_error"
---| "entry_appended"
---| "bash_execution_update"
---| "queue_update"
---| "response"
---| "_process_exit"
---| "_stderr"

--- https://github.com/earendil-works/pi/blob/main/packages/ai/src/types.ts
---@alias pi.AssistantMessageEventType
---| "start"
---| "text_start"
---| "text_delta"
---| "text_end"
---| "thinking_start"
---| "thinking_delta"
---| "thinking_end"
---| "toolcall_start"
---| "toolcall_delta"
---| "toolcall_end"
---| "done"
---| "error"

--- https://github.com/earendil-works/pi/blob/main/packages/coding-agent/src/modes/rpc/rpc-types.ts
---@alias pi.RpcCommandType
---| "prompt"
---| "steer"
---| "follow_up"
---| "abort"
---| "abort_retry"
---| "bash"
---| "abort_bash"
---| "new_session"
---| "switch_session"
---| "get_messages"
---| "get_commands"
---| "get_state"
---| "set_thinking_level"
---| "clear_queue"
---| "set_steering_mode"
---| "set_follow_up_mode"
---| "cycle_thinking_level"
---| "set_model"
---| "cycle_model"
---| "get_available_models"
---| "get_available_thinking_levels"
---| "set_session_name"
---| "set_auto_compaction"
---| "extension_ui_response"
---| "get_tree"
---| "get_session_stats"
---| "get_entries"
---| "get_fork_messages"
---| "fork"
---| "clone"

---@class pi.RpcImageContent
---@field type "image"
---@field data string base64-encoded
---@field mimeType string

---@class pi.RpcCommand
---@field type pi.RpcCommandType
---@field id? string
---@field message? string
---@field images? pi.RpcImageContent[]
---@field sessionPath? string
---@field value? string
---@field confirmed? boolean
---@field cancelled? boolean
---@field [string] any

--- https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/rpc.md
---@class pi.RpcEvent
---@field type pi.RpcEventType
---@field assistantMessageEvent? { type: pi.AssistantMessageEventType, delta?: string, toolCall?: pi.ToolCall }
---@field toolName? string
---@field toolCallId? string
---@field args? table
---@field result? { content?: table[], details?: table }
---@field isError? boolean
---@field command? string
---@field success? boolean
---@field data? table
---@field code? integer
---@field error? string
---@field errorMessage? string
---@field attempt? integer
---@field maxAttempts? integer
---@field delayMs? integer
---@field source? string summarization_retry_attempt_start: "compaction" | "branchSummary"
---@field reason? string compaction summarization reason: "manual" | "threshold" | "overflow"
---@field id? string
---@field method? string
---@field message? string|{ role?: string, customType?: string, details?: table, timestamp?: integer, stopReason?: string, errorMessage?: string, [string]: any }
---@field messages? table[]
---@field notifyType? "info"|"warning"|"error"
---@field options? string[]
---@field timeout? integer
---@field title? string
---@field prefill? string
---@field placeholder? string
---@field [string] any

---@class pi.ToolCall
---@field id string
---@field name string
---@field arguments string|table

---@class pi.Rpc
---@field _job_id integer?
---@field _handler fun(msg: pi.RpcEvent)?
---@field _pending table<string, fun(msg: pi.RpcEvent)>
---@field _tab pi.TabId
---@field _req_id integer
---@field _stdout_parts string[] Chunks of the not-yet-complete trailing stdout line
local Rpc = {}
Rpc.__index = Rpc

local Config = require("pi.config")
local Cli = require("pi.cli")
local Notify = require("pi.notify")
local CommandsCache = require("pi.cache.commands")
local Json = require("pi.json")

local DEBUG_OVERRIDE = nil ---@type boolean?

--- Per-project log state: tracks which log files have been reset this session.
---@type table<string, boolean>
local log_reset_done = {}

local function debug_enabled()
    if DEBUG_OVERRIDE ~= nil then
        return DEBUG_OVERRIDE
    end
    return Config.options.debug
end

--- Cached at module load time (main loop safe).
local log_path ---@type string
do
    local cwd = vim.fn.getcwd()
    local slug = cwd:gsub("^/", ""):gsub("/", "--")
    if slug == "" then
        slug = "root"
    end
    log_path = vim.fn.stdpath("log") .. "/pi/" .. slug .. "/rpc.log"
end

--- Recursively create directories (libuv-safe, no vim.fn).
---@param dir string
local function mkdirp(dir)
    local stat = vim.uv.fs_stat(dir)
    if stat then
        return
    end
    local parent = dir:match("(.+)/[^/]+$")
    if parent then
        mkdirp(parent)
    end
    vim.uv.fs_mkdir(dir, 493) -- 0755
end

--- Reset a log file (creates parent directories if needed).
---@param path string
local function reset_log(path)
    local dir = path:match("(.+)/[^/]+$")
    if dir then
        mkdirp(dir)
    end
    local file = io.open(path, "w")
    if file then
        file:close()
    end
    log_reset_done[path] = true
end

---@param tag string
---@param msg table|string
local function log(tag, msg)
    if not debug_enabled() then
        return
    end
    if not log_reset_done[log_path] then
        reset_log(log_path)
    end
    local file = io.open(log_path, "a")
    if not file then
        return
    end
    local ts = os.date("%H:%M:%S")
    local json
    if type(msg) == "string" then
        json = msg
    else
        local ok_encode, encoded = pcall(vim.json.encode, msg)
        -- Deep messages (e.g. a 1000+ level get_tree tree) exceed cjson's
        -- encode nesting cap too; log a depth-bounded inspect instead.
        json = ok_encode and encoded or vim.inspect(msg, { depth = 8 })
    end
    file:write(string.format("[%s] [%s] %s\n\n\n", ts, tag, json))
    file:close()
end

---@return pi.RpcAdapterContext
local function adapter_context()
    return {
        set_commands = function(commands)
            if type(commands) ~= "table" then
                vim.schedule(function()
                    Notify.error("RPC ctx.set_commands expects a command list table")
                end)
                return
            end
            CommandsCache.set(commands)
        end,
    }
end

---@param mapper function
---@param msg table
---@return table?
local function map_event(mapper, msg)
    local ok, mapped = pcall(mapper, vim.deepcopy(msg), adapter_context())
    if not ok then
        vim.schedule(function()
            Notify.error("RPC map_event error: " .. tostring(mapped))
        end)
        return msg
    end
    if mapped == nil then
        return nil
    end
    if type(mapped) ~= "table" then
        vim.schedule(function()
            Notify.error("RPC map_event must return an event table or nil")
        end)
        return msg
    end
    if type(mapped.type) ~= "string" or mapped.type == "" then
        vim.schedule(function()
            Notify.error("RPC map_event returned an event without a string type")
        end)
        return msg
    end
    return mapped
end

---@param mapper function
---@param cmd table
---@return table?
local function map_command(mapper, cmd)
    local ok, mapped = pcall(mapper, cmd, adapter_context())
    if not ok then
        vim.schedule(function()
            Notify.error("RPC map_command error: " .. tostring(mapped))
        end)
        return nil
    end
    if mapped == nil then
        return nil
    end
    if type(mapped) ~= "table" then
        vim.schedule(function()
            Notify.error("RPC map_command must return a command table or nil")
        end)
        return nil
    end
    if type(mapped.id) ~= "string" or mapped.id == "" then
        vim.schedule(function()
            Notify.error("RPC map_command returned a command without a string id")
        end)
        return nil
    end
    return mapped
end

---@type table<string, true>
local warned = {}

---@param tab pi.TabId
---@return pi.Rpc
function Rpc.new(tab)
    local self = setmetatable({}, Rpc)
    self._job_id = nil
    self._handler = nil
    self._pending = {}
    self._tab = tab
    self._req_id = 1
    self._stdout_parts = {}
    return self
end

---@param msg pi.RpcEvent
function Rpc:_dispatch(msg)
    local event_mapper = Config.options.rpc and Config.options.rpc.map_event
    if type(event_mapper) == "function" then
        msg = map_event(event_mapper, msg) --[[@as pi.RpcEvent]]
    end
    if not msg or not msg.type then
        return
    end

    log("incoming", msg)

    -- A throwing handler or pending callback must never propagate out of
    -- _dispatch: it would abort _on_stdout before the trailing partial line is
    -- stored in _stdout_parts, permanently desyncing line reassembly.
    if self._handler then
        local ok, err = pcall(self._handler, msg)
        if not ok then
            log("ERROR", "handler error: " .. tostring(err))
            vim.schedule(function()
                Notify.error("RPC event handler error: " .. tostring(err))
            end)
        end
    end

    -- Only responses consume pending callbacks: streamed events may carry the
    -- same id (e.g. bash_execution_update echoes its bash command's id) and
    -- must not eat the one-shot response callback.
    if msg.type == "response" and msg.id and self._pending[msg.id] then
        local cb = self._pending[msg.id]
        self._pending[msg.id] = nil
        local ok, err = pcall(cb, msg)
        if not ok then
            log("ERROR", "response callback error: " .. tostring(err))
            vim.schedule(function()
                Notify.error("RPC response callback error: " .. tostring(err))
            end)
        end
    end
end

---@class pi.RpcStartOpts
---@field subagent? boolean false marks a child (sub-session) process.
---@field cwd? string Working directory for the pi process (default: Neovim's cwd).
---@field worktree_path? string Worktree root published to extensions as `PI_NVIM_WORKTREE_PATH`.
---@field extra_args? string[] Extra CLI args forwarded to `Cli.command` (session bootstrap, e.g. `--fork`).
---@field tools? string[] Child tool allowlist, forwarded to the CLI as `--tools` (replacing any `--tools` from cli.args).

---@return boolean
---@param opts? pi.RpcStartOpts
function Rpc:start(opts)
    opts = opts or {}
    if self._job_id then
        return true
    end
    -- `jobstart` would fail with an opaque -1 for a missing directory, which
    -- our generic "failed to start" message cannot explain. Surface the real
    -- cause (usually a worktree that was removed underneath the session).
    if type(opts.cwd) == "string" and opts.cwd ~= "" and vim.fn.isdirectory(opts.cwd) == 0 then
        Notify.error("Working directory does not exist: " .. opts.cwd)
        return false
    end
    self._stdout_parts = {}
    -- A stale process's pending callbacks must never survive into the new one.
    self._pending = {}
    local cmd = Cli.command({ subagent = opts.subagent, tools = opts.tools, extra_args = opts.extra_args })
    -- The bundled vision extension reads its configured model from this
    -- runtime file on every input event (config.setup keeps it published).
    -- The auto-title extension reads its options from PI_NVIM_TITLE_FILE on
    -- every turn_end event (same live-reload rationale).
    -- The model-scope bridge writes the backend scope (--models /
    -- enabledModels) to PI_NVIM_SCOPE_FILE once per session_start. The path
    -- is per-tab: project settings (.pi/settings.json) resolve against the
    -- session cwd, so two tabs may legitimately see different scopes. Remove
    -- any stale file first — a dead process's scope must never leak into the
    -- new process' :PiSelectModel fallback.
    local scope_path = require("pi.scoped_models").state_path(self._tab)
    os.remove(scope_path)
    -- The todo extension reads its options (enabled / remind_after_turns /
    -- max_items) from PI_NVIM_TODO_FILE. Republish here so a process spawned
    -- before any setup() call still sees the resolved defaults; config.setup
    -- republishes on every live setup() call, and the extension re-reads the
    -- file on every context event, so option changes apply without respawning
    -- the RPC process (same rationale as the title file).
    require("pi.todo.tool_ui").publish(Config.options.todo)
    -- Same rationale for the bg-tasks completion-wake policy: a process spawned before
    -- any setup() call must still see the resolved policy, and the module also
    -- republishes `present` on focus changes.
    require("pi.tasks").publish(Config.options.background_tasks)
    -- The bundled pi2-compaction extension re-reads its whole option tree
    -- (cleaner / checkpoint / state / prune / owner) from this runtime file on
    -- every compaction event, and config.setup() republishes it on every live
    -- setup() call — so option changes apply without respawning the RPC
    -- process (same rationale as todo/bg-tasks).
    require("pi.compaction.extension").publish(Config.options.compaction and Config.options.compaction.extension)
    -- The ask extension reads its options (enabled / max_questions / max_options /
    -- allow_free_text / timeout_ms) from PI_NVIM_ASK_FILE on every tool call and
    -- before_agent_start event. Republish here so a process spawned before any
    -- setup() call still sees the resolved defaults; config.setup republishes on
    -- every live setup() call, so option changes apply without respawning the
    -- RPC process (same rationale as the todo file).
    require("pi.ask").publish(Config.options.ask)
    -- The goal extension reads its options from PI_NVIM_GOAL_FILE on every
    -- relevant event; republish here so a process spawned before setup() still
    -- sees the resolved defaults (same rationale as todo/ask).
    require("pi.goal").publish(Config.options.goal)
    local env = {
        PI_NVIM_VISION_FILE = require("pi.vision").state_path(),
        PI_NVIM_TITLE_FILE = require("pi.title").state_path(),
        PI_NVIM_SCOPE_FILE = scope_path,
        PI_NVIM_TODO_FILE = require("pi.todo.tool_ui").state_path(),
        -- The ask extension re-reads its question/option limits, free-text flag
        -- and timeout from this file on every tool call.
        PI_NVIM_ASK_FILE = require("pi.ask").state_path(),
        -- The bg-tasks extension re-reads its completion-wake policy (and whether a
        -- human is at the editor) from this file at every paid-turn decision.
        PI_NVIM_BG_TASKS_FILE = require("pi.tasks").state_path(),
        -- The pi2-compaction extension re-reads its cleaner/checkpoint/state/
        -- prune options from this file on every compaction event.
        PI_NVIM_COMPACTION_FILE = require("pi.compaction.extension").state_path(),
        -- The goal extension re-reads its config and evaluator options from
        -- this runtime file.
        PI_NVIM_GOAL_FILE = require("pi.goal").state_path(),
    }
    -- Extensions (e.g. subagent.ts) must know this process runs inside an
    -- isolated git worktree. The spawn-time env is the only channel that
    -- cannot be clobbered by a concurrent session, and it is absent for
    -- ordinary sessions, so an extension can test for its presence.
    if type(opts.worktree_path) == "string" and opts.worktree_path ~= "" then
        env.PI_NVIM_WORKTREE_PATH = opts.worktree_path
    end
    local job_opts = {
        env = env,
        on_stdout = function(_, data)
            self:_on_stdout(data)
        end,
        on_stderr = function(_, data)
            self:_on_stderr(data)
        end,
        on_exit = function(job_id, code)
            -- Guard against a stale process (e.g. one that exited just as a new
            -- start() replaced self._job_id) settling the live one. Compare
            -- with ~= rather than ==: after an intentional stop() self._job_id
            -- is nil but the _process_exit dispatch must still happen.
            if self._job_id and job_id ~= self._job_id then
                return
            end
            self:_on_exit(code)
        end,
        stdout_buffered = false,
        stderr_buffered = false,
    }
    -- pi resolves project context, tool paths and session storage from the
    -- process cwd (it has no --cwd flag), so an explicit cwd is the only way
    -- to actually run a session in a worktree. jobstart's cwd does not touch
    -- Neovim's own cwd.
    if type(opts.cwd) == "string" and opts.cwd ~= "" then
        job_opts.cwd = opts.cwd
    end
    self._job_id = vim.fn.jobstart(cmd, job_opts)
    if self._job_id <= 0 then
        Notify.error("Failed to start process. Is 'pi' installed?")
        self._job_id = nil
        return false
    end
    return true
end

---@param cmd pi.RpcCommand
---@param callback? fun(msg: pi.RpcEvent)
---@return boolean
function Rpc:send(cmd, callback)
    if not self._job_id then
        Notify.error("Process not running")
        return false
    end
    if not cmd.id then
        cmd.id = self._tab .. ":" .. self._req_id
        self._req_id = self._req_id + 1
    end

    local command_mapper = Config.options.rpc and Config.options.rpc.map_command
    if type(command_mapper) == "function" then
        cmd = map_command(command_mapper, cmd) --[[@as pi.RpcCommand]]
    end
    if not cmd then
        return false
    end

    if callback then
        self._pending[cmd.id] = callback
    end
    log("outgoing", cmd)
    local ok, payload = pcall(vim.json.encode, cmd)
    if not ok then
        if callback then
            self._pending[cmd.id] = nil
        end
        Notify.error("Failed to encode RPC command: " .. tostring(payload))
        return false
    end
    local sent_ok, n = pcall(vim.fn.chansend, self._job_id, payload .. "\n")
    if not sent_ok or n == 0 then
        if callback then
            self._pending[cmd.id] = nil
        end
        Notify.error("Failed to send RPC command" .. (sent_ok and "" or (": " .. tostring(n))))
        return false
    end
    return true
end

---@param fn fun(msg: pi.RpcEvent)
function Rpc:set_handler(fn)
    self._handler = fn
end

function Rpc:stop()
    if self._job_id then
        vim.fn.jobstop(self._job_id)
        self._job_id = nil
    end
    self._stdout_parts = {}
    self._pending = {}
end

---@return boolean
function Rpc:is_running()
    return self._job_id ~= nil
end

---@param line string
function Rpc:_decode_line(line)
    local ok, msg = pcall(vim.json.decode, line)
    if ok and msg then
        self:_dispatch(msg)
        return
    end

    -- vim.json (lua-cjson) hard-caps nesting at depth 1000, so deep payloads
    -- such as the get_tree response for a session with ~500+ messages fail to
    -- decode. Retry with the depth-tolerant decoder (pi.json) before giving up.
    local cjson_err = tostring(msg)
    local decoded, fallback_err = Json.decode(line)
    if decoded ~= nil then
        self:_dispatch(decoded)
        return
    end

    local err = fallback_err and (cjson_err .. " (fallback: " .. fallback_err .. ")") or cjson_err
    log("ERROR", "Failed to decode: " .. err .. " | " .. line)
    vim.schedule(function()
        Notify.warn("Failed to decode RPC message: " .. err)
    end)
end

---@param data string[]?
function Rpc:_on_stdout(data)
    if not data then
        return
    end
    -- nvim splits job stdout on newlines: data[1] continues the previous
    -- partial line, data[2..#data-1] are complete lines, and data[#data] is the
    -- new trailing partial ("" when the chunk ended on a newline).
    --
    -- A response can be a single very large line (e.g. get_messages for a big
    -- session). Accumulate its chunks in a table and concat only once the line
    -- is complete: growing the partial via repeated string concatenation is
    -- O(n^2) and took seconds for multi-MB responses.
    if #data == 1 then
        -- No newline in this chunk: extend the pending partial line.
        if data[1] ~= "" then
            self._stdout_parts[#self._stdout_parts + 1] = data[1]
        end
        return
    end

    -- data[1] completes the pending partial line.
    self._stdout_parts[#self._stdout_parts + 1] = data[1]
    local line = table.concat(self._stdout_parts)
    if line ~= "" then
        self:_decode_line(line)
    end

    -- Middle elements are already-complete lines.
    for i = 2, #data - 1 do
        if data[i] ~= "" then
            self:_decode_line(data[i])
        end
    end

    -- Last element is the new trailing partial line.
    self._stdout_parts = { data[#data] }
end

---@param data string[]?
function Rpc:_on_stderr(data)
    if not data then
        return
    end
    for _, line in ipairs(data) do
        if line ~= "" then
            self:_dispatch({ type = "_stderr", message = line })
        end
    end
end

---@param code integer
function Rpc:_on_exit(code)
    self._job_id = nil
    self._stdout_parts = {}
    -- Settle every waiter so a crashed process cannot leave callers hanging:
    -- drop the table first (a callback may re-enter send()) and reply with a
    -- synthetic failure response. Intentional stop() clears _pending before
    -- this runs, so those callers stay silent.
    local pending = self._pending
    self._pending = {}
    for id, cb in pairs(pending) do
        local ok, err = pcall(cb, {
            type = "response",
            id = id,
            success = false,
            error = "process exited (code " .. tostring(code) .. ")",
        })
        if not ok then
            vim.schedule(function()
                Notify.error("RPC response callback error: " .. tostring(err))
            end)
        end
    end
    self:_dispatch({ type = "_process_exit", code = code })
end

function Rpc.toggle_debug()
    DEBUG_OVERRIDE = not debug_enabled()
    if debug_enabled() then
        reset_log(log_path)
        Notify.info("Debug ON -> " .. log_path)
    else
        Notify.info("Debug OFF")
    end
end

---@param event_type string
function Rpc.log_unhandled(event_type)
    if warned[event_type] then
        return
    end

    warned[event_type] = true

    log("UNHANDLED", event_type)

    if debug_enabled() then
        vim.schedule(function()
            Notify.warn("Unhandled event: " .. event_type)
        end)
    end
end

return Rpc
