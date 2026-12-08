-- Startup benchmark for pi.nvim (run via `make bench`, or by hand).
--
--   nvim --headless -u ~/.config/nvim/init.lua -l scripts/bench/startup.lua
--
-- Measures the thing a user waits for: press `<leader>ap` in a FRESH Neovim with
-- the real config, and time it until (a) the chat prompt is usable and (b) the
-- backend has reported its state. `pi` is lazy-loaded on that key, so the plugin
-- load, `pi.setup()` (including the subsession status rebuild), the session
-- create, the `pi` process spawn and the first RPC round trips all land inside
-- the measurement — which is exactly the startup budget AGENTS.md calls a hard
-- budget.
--
-- One run per Neovim process. Prints ONE line of JSON on stdout:
--
--   {prompt_ms, ready_ms, setup_ms, rebuild_ms, spawn_ms, get_or_create_ms,
--    chat_new_ms, module_load_ms,
--    rpc: {get_state_ms, get_commands_ms, get_available_models_ms}}
--
-- and a human-readable per-phase table on stderr. A phase that did not happen in
-- this run (a function was renamed or removed, a call is skipped, the backend
-- never answered) is `null`, never an error: a measurement must not break
-- because the code under measurement changed shape. `rebuild_ms` follows the
-- startup-path rebuild across its historical names (`rebuild_statuses`,
-- `rebuild_visible_statuses`), because the honest question is "how long does the
-- status rebuild block startup", not "is one particular function spelled that
-- way".
--
-- Nothing is ever submitted to the agent, so no model call is made.
--
-- Env:
--   PI_BENCH_LOG        JSONL detail log (marks + spans + one summary row); optional
--   PI_BENCH_KEYS       key chord to press (default ",ap" — the user's leader is ",")
--   PI_BENCH_TIMEOUT_MS per milestone budget (default 60000)
--   PI_BENCH_SETTLE_MS  how long to wait after `ready` for the async RPC tail
--                       (get_commands / get_available_models), so those columns
--                       are not nulled by the benchmark's own impatience (2000)
--   PI_BENCH_COLUMNS    editor width to emulate (default 220; headless is 80x24)
--   PI_BENCH_LINES      editor height to emulate (default 55)
--
-- The plugin is lazy-loaded, so wrapping `require` here — after the user's
-- init.lua has run, before the key is pressed — still sees every `pi.*` module
-- land. Point PI_DEV_DIR at a worktree to measure the worktree instead of the
-- installed copy (`.agents/skills/develop/references/gotchas.md`, G23); the
-- resolved plugin path is printed as evidence.

local uv = vim.uv or vim.loop

---@return number # milliseconds, monotonic
local function now_ms()
    return uv.hrtime() / 1e6
end

---@type number?
local t0 = nil

---@return number?
local function since_t0()
    if not t0 then
        return nil
    end
    return now_ms() - t0
end

-- Detail log (JSONL) ---------------------------------------------------------

local log_fh = nil
do
    local path = os.getenv("PI_BENCH_LOG")
    if path and path ~= "" then
        -- One run per process: truncate, so a stale run can never be aggregated
        -- as if it were this one.
        local ok, fh = pcall(io.open, path, "w")
        if ok and fh then
            log_fh = fh
        end
    end
end

local log_seq = 0

---@param ev string
---@param phase string
---@param dur_ms? number
---@param extra? table
local function log_row(ev, phase, dur_ms, extra)
    if not log_fh then
        return
    end
    log_seq = log_seq + 1
    local row = {
        seq = log_seq,
        ev = ev,
        phase = phase,
        at_ms = since_t0(),
        dur_ms = dur_ms,
        extra = extra,
    }
    local ok, line = pcall(vim.json.encode, row)
    if ok then
        pcall(log_fh.write, log_fh, line, "\n")
    end
end

-- Phase accumulators ---------------------------------------------------------

--- Durations of named spans (ms). Free-form: only the keys named in the summary
--- below reach stdout; everything else stays in the JSONL log as evidence.
---@type table<string, number>
local dur = {}

--- Absolute milestones, ms since t0.
---@type table<string, number>
local mark = {}

--- First round-trip latency per RPC command type.
---@type table<string, number>
local rpc_rtt = {}

---@param phase string
---@param ms number
local function add_dur(phase, ms)
    dur[phase] = (dur[phase] or 0) + ms
end

---@param name string
local function set_mark(name)
    if mark[name] == nil then
        mark[name] = since_t0()
    end
end

-- Instrumentation ------------------------------------------------------------

--- Wrap `mod[key]` so every call is timed. `sum` adds every call, `first` keeps
--- only the first one. A missing function is skipped silently: the measurement
--- degrades to `null`, it never fails. A wrapped function that throws still
--- records its span (the time was spent) and then re-raises, so a swallowed
--- `pcall` can never make a phase look absent.
---@param mod any
---@param key string
---@param phase string
---@param mode? "sum"|"first"
---@return boolean installed
local function wrap(mod, key, phase, mode)
    local orig = type(mod) == "table" and mod[key] or nil
    if type(orig) ~= "function" then
        return false
    end
    mod[key] = function(...)
        local started = now_ms()
        local ok, a, b, c = pcall(orig, ...)
        local d = now_ms() - started
        if mode == "first" then
            if dur[phase] == nil then
                dur[phase] = d
            end
        else
            add_dur(phase, d)
        end
        log_row("span", phase, d, ok and nil or { err = tostring(a) })
        if not ok then
            error(a, 0)
        end
        return a, b, c
    end
    return true
end

--- RPC command type -> summary key. Only these reach stdout.
local RPC_WATCH = {
    get_state = "get_state",
    get_commands = "get_commands",
    get_available_models = "get_available_models",
}

--- Wrap `Rpc:send` to time request -> callback latency per command type, and
--- `Rpc:start` to time the `pi` process spawn itself.
---@param Rpc table pi.rpc module (the class table)
local function instrument_rpc(Rpc)
    wrap(Rpc, "start", "spawn", "sum")

    local orig_send = Rpc.send
    if type(orig_send) ~= "function" then
        return
    end
    Rpc.send = function(self, cmd, callback)
        local kind = type(cmd) == "table" and cmd.type or nil
        local watched = kind and RPC_WATCH[kind] or nil
        if not watched then
            return orig_send(self, cmd, callback)
        end
        local started = now_ms()
        log_row("mark", "send:" .. kind)
        local wrapped_cb = function(res, ...)
            local d = now_ms() - started
            if rpc_rtt[watched] == nil then
                rpc_rtt[watched] = d
            end
            log_row("span", "rtt:" .. kind, d)
            if callback then
                return callback(res, ...)
            end
            return nil
        end
        return orig_send(self, cmd, wrapped_cb)
    end
end

--- Modules wrapped as soon as they are loaded: module name -> { fn -> { phase, mode } }.
--- Several names may share one phase (the startup-path rebuild was renamed once
--- already). Everything here is optional: a rename removes a number, it does not
--- break the run.
local WRAPS = {
    ["pi"] = {
        setup = { "setup", "sum" },
        toggle = { "toggle", "sum" },
    },
    ["pi.subsessions"] = {
        rebuild_statuses = { "rebuild", "sum" },
        rebuild_visible_statuses = { "rebuild", "sum" },
        -- Deferred backstop: scheduling only, so it gets its own log-only name
        -- instead of inflating the synchronous `rebuild_ms`.
        schedule_background_rebuild = { "rebuild_bg", "sum" },
    },
    ["pi.sessions.manager"] = { get_or_create = { "get_or_create", "first" } },
    ["pi.ui.chat"] = { new = { "chat_new", "first" } },
}

---@type table<string, boolean>
local wrapped = {}

---@param name string
local function install_module_wraps(name)
    if wrapped[name] then
        return
    end
    local mod = package.loaded[name]
    if type(mod) ~= "table" then
        return
    end
    wrapped[name] = true
    if name == "pi.rpc" then
        instrument_rpc(mod)
        return
    end
    local spec = WRAPS[name]
    if not spec then
        return
    end
    for key, entry in pairs(spec) do
        wrap(mod, key, entry[1], entry[2])
    end
end

local installed = false

--- Wrap the global `require` so every `pi.*` module load is charged to
--- `module_load` and gets its own wraps installed the moment it lands. Must run
--- before the `<leader>ap` keypress (the plugin is lazy-loaded on it).
local function install()
    if installed then
        return
    end
    installed = true

    local orig_require = require
    local depth = 0
    _G.require = function(name)
        if type(name) ~= "string" then
            return orig_require(name)
        end
        local top = depth == 0
        local started = now_ms()
        depth = depth + 1
        -- pcall + rethrow: a failed require must not leave `depth` inflated, or
        -- every later top-level require would be mis-booked as nested.
        local ok, a, b = pcall(orig_require, name)
        depth = depth - 1
        if not ok then
            error(a, 0)
        end
        local d = now_ms() - started
        if top and (name == "pi" or name:sub(1, 3) == "pi.") then
            add_dur("module_load", d)
            log_row("span", "require:" .. name, d)
        elseif d >= 2 then
            log_row("span", "require:" .. name, d)
        end
        install_module_wraps(name)
        return a, b
    end
end

-- Driver ---------------------------------------------------------------------

---@return pi.Session?
local function session()
    -- package.loaded, never `require`: loading the manager from here would pull
    -- the plugin in from whatever copy is on the runtimepath (the installed lazy
    -- checkout, not necessarily the tree under test) and measure the wrong code.
    local Sessions = package.loaded["pi.sessions.manager"]
    if type(Sessions) ~= "table" then
        return nil
    end
    local ok, s = pcall(Sessions.get)
    if not ok then
        return nil
    end
    return s
end

---@return boolean
local function prompt_focused()
    local s = session()
    if not (s and s.chat) then
        return false
    end
    local ok, focused = pcall(function()
        return s.chat:has_prompt_focus()
    end)
    if ok and focused then
        set_mark("prompt")
        return true
    end
    return false
end

---@return boolean
local function backend_state()
    local s = session()
    if s and s.model_state ~= nil then
        set_mark("ready")
        return true
    end
    return false
end

---@param v number?
---@return string
local function jnum(v)
    if type(v) ~= "number" then
        return "null"
    end
    return string.format("%.1f", v)
end

--- The stdout contract, built as a string so absent phases are an explicit
--- `null` (a table with nil fields would just drop the key).
---@return string
local function summary_json()
    return table.concat({
        '{"prompt_ms":',
        jnum(mark.prompt),
        ',"ready_ms":',
        jnum(mark.ready),
        ',"setup_ms":',
        jnum(dur.setup),
        ',"rebuild_ms":',
        jnum(dur.rebuild),
        ',"spawn_ms":',
        jnum(dur.spawn),
        ',"get_or_create_ms":',
        jnum(dur.get_or_create),
        ',"chat_new_ms":',
        jnum(dur.chat_new),
        ',"module_load_ms":',
        jnum(dur.module_load),
        ',"rpc":{"get_state_ms":',
        jnum(rpc_rtt.get_state),
        ',"get_commands_ms":',
        jnum(rpc_rtt.get_commands),
        ',"get_available_models_ms":',
        jnum(rpc_rtt.get_available_models),
        "}}",
    })
end

--- Which checkout is being measured. Evidence, not decoration: `make bench` must
--- be able to prove it timed this worktree and not the installed lazy copy.
---@return string
local function pi_source()
    local ok, files = pcall(vim.api.nvim_get_runtime_file, "lua/pi/init.lua", true)
    if not ok or type(files) ~= "table" or #files == 0 then
        return "(no lua/pi/init.lua on the runtimepath — did the key fire?)"
    end
    return table.concat(files, "  ")
end

---@param keys string
local function report(keys)
    local rows = {
        { "prompt (t0 -> focus)", mark.prompt },
        { "ready (t0 -> state)", mark.ready },
        { "module_load (require pi*)", dur.module_load },
        { "setup (pi.setup)", dur.setup },
        { "  rebuild (subsessions)", dur.rebuild },
        { "toggle (pi.toggle)", dur.toggle },
        { "get_or_create", dur.get_or_create },
        { "  spawn (Rpc:start)", dur.spawn },
        { "  chat_new (Chat.new)", dur.chat_new },
        { "rpc get_state", rpc_rtt.get_state },
        { "rpc get_commands", rpc_rtt.get_commands },
        { "rpc get_available_models", rpc_rtt.get_available_models },
    }
    local out = {
        string.format('pi.nvim startup bench  keys="%s"  nvim=%s', keys, tostring(vim.version())),
        "pi = " .. pi_source(),
        "",
        string.format("  %-30s %9s", "phase", "ms"),
        string.format("  %-30s %9s", "------------------------------", "---------"),
    }
    for _, row in ipairs(rows) do
        local value = row[2]
        out[#out + 1] = string.format("  %-30s %9s", row[1], value and string.format("%.1f", value) or "-")
    end
    out[#out + 1] = "  (phase absent: shown as '-' here, \"null\" in the JSON)"
    io.stderr:write(table.concat(out, "\n"), "\n")
end

--- Run the measurement. Never raises past this point: a broken or unavailable
--- step leaves its phase `null` and the run still reports what it did measure.
---@param keys string
local function run(keys)
    local timeout = tonumber(os.getenv("PI_BENCH_TIMEOUT_MS") or "") or 60000
    local settle = tonumber(os.getenv("PI_BENCH_SETTLE_MS") or "") or 2000
    local columns = tonumber(os.getenv("PI_BENCH_COLUMNS") or "") or 220
    local lines = tonumber(os.getenv("PI_BENCH_LINES") or "") or 55
    local poll = 5

    -- A headless UI is 80x24; the user's editor is not, and layout work scales
    -- with the window. Best effort: a headless Neovim may refuse to resize.
    pcall(function()
        vim.o.columns = columns
        vim.o.lines = lines
    end)

    t0 = now_ms()
    local termcodes = vim.api.nvim_replace_termcodes(keys, true, false, true)
    local ok, err = pcall(vim.api.nvim_feedkeys, termcodes, "mx", false)
    if not ok then
        log_row("mark", "feedkeys_error", nil, { err = tostring(err) })
        io.stderr:write("bench: feedkeys failed: " .. tostring(err) .. "\n")
    end
    log_row("mark", "t0")

    local created = vim.wait(timeout, function()
        if session() ~= nil then
            set_mark("session")
            return true
        end
        return false
    end, poll)

    -- No session means the key never fired (wrong chord, plugin not loaded):
    -- there is nothing to focus and nothing to be ready, so report what we have
    -- instead of burning three more timeouts.
    if created then
        vim.wait(timeout, prompt_focused, poll)
        vim.wait(timeout, backend_state, poll)

        -- Let the async tail land. Not part of prompt_ms/ready_ms: this only
        -- stops the get_commands / get_available_models columns from being cut
        -- off by the benchmark's own exit.
        vim.wait(settle, function()
            return rpc_rtt.get_state ~= nil and rpc_rtt.get_commands ~= nil and rpc_rtt.get_available_models ~= nil
        end, 10)
    end

    log_row("mark", "done")
end

install()

local keys = os.getenv("PI_BENCH_KEYS") or ",ap"
local ok_run, err_run = pcall(run, keys)
if not ok_run then
    io.stderr:write("bench: measurement aborted: " .. tostring(err_run) .. "\n")
end

local json = summary_json()
-- `print` writes to the message area (stderr in headless); the machine-readable
-- line must be alone on stdout.
io.write(json, "\n")
log_row("summary", "startup", nil, { line = json })
if log_fh then
    pcall(log_fh.flush, log_fh)
    pcall(log_fh.close, log_fh)
end
report(keys)

local decodes = pcall(vim.json.decode, json)
vim.cmd(decodes and "cq 0" or "cq 1")
