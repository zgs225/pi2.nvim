--- Report pi.nvim's attention and agent run state to the host terminal.
---
--- Uses the Program Status Protocol OSC 7501 (rev 0.4) with optional WezTerm
--- (`OSC 1337 SetUserVar`) and tmux (DCS passthrough + pane options) bridges.
--- All configuration is read at call time (G20); nothing here touches the
--- terminal, environment or a subprocess on the setup path.

local Config = require("pi.config")

local M = {}

---@alias pi.TerminalStatusState "idle"|"working"|"done"|"blocked"|"error"|"clear"
---@alias pi.TerminalStatusKind "permission"|"question"|"auth"
---@alias pi.TerminalStatusWriter fun(seq: string)
---@alias pi.TerminalStatusTmuxRunner fun(args: string[], opts: { sync: boolean })

---@class pi.TerminalStatusReport
---@field state pi.TerminalStatusState
---@field kind? pi.TerminalStatusKind
---@field msg? string
---@field app? string

---@class pi.TerminalStatusUnseen
---@field kind "error"|"done"
---@field message? string

local ESC = "\27"
local ST = ESC .. "\\"
local OSC_7501 = ESC .. "]7501;"
local OSC_1337 = ESC .. "]1337;SetUserVar="
local ELLIPSIS = "…"
local DEFAULT_APP = "pi"
local MAX_MSG_BYTES = 2048
local MAX_ERROR_BYTES = 200
local MAX_APP_LEN = 32
local AUGROUP_NAME = "PiTerminalStatus"
local TMUX_OPTIONS = { "@pi_status", "@pi_kind", "@pi_msg", "@pi_app" }

---@type pi.TerminalStatusWriter?
local injected_writer = nil
---@type pi.TerminalStatusTmuxRunner?
local injected_tmux_runner = nil
---@type table<string, string|nil>?
local injected_env = nil

---@type table<pi.Session, pi.TerminalStatusUnseen>
local unseen = setmetatable({}, { __mode = "k" })

---@type boolean
local schedule_pending = false
---@type integer
local generation = 0
---@type boolean
local shutting_down = false
---@type string?
local last_key = nil
---@type pi.TerminalStatusState?
local last_state = nil
---@type boolean
local emitted_any = false
---@type boolean
local tmux_touched = false
---@type integer?
local augroup_id = nil
---@type boolean
local autocmds_set = false

---@param input any
---@param limit integer byte limit including a trailing ellipsis
---@return string
local function utf8_safe_prefix(input, limit)
    local s = input
    if #s <= limit then
        return s
    end
    if limit <= 0 then
        return ""
    end
    local cut = limit
    while cut > 0 do
        local next_byte = string.byte(s, cut + 1)
        if not next_byte or next_byte < 0x80 or next_byte > 0xBF then
            break
        end
        cut = cut - 1
    end
    return s:sub(1, cut)
end

--- Replace C0/DEL and UTF-8 C1 controls with spaces, keep other bytes intact
--- (so normal multi-byte UTF-8 is never corrupted), trim, then truncate on a
--- UTF-8 boundary.
---@param input any
---@param limit? integer maximum decoded bytes (default 2048)
---@return string
local function sanitize_text(input, limit)
    if type(input) ~= "string" then
        return ""
    end
    local out = {}
    local i, n = 1, #input
    while i <= n do
        local b = string.byte(input, i)
        if b < 0x20 or b == 0x7F then
            out[#out + 1] = " "
            i = i + 1
        elseif b == 0xC2 and i < n then
            local b2 = string.byte(input, i + 1)
            if b2 and b2 >= 0x80 and b2 <= 0x9F then
                out[#out + 1] = " "
                i = i + 2
            else
                out[#out + 1] = string.char(b)
                i = i + 1
            end
        else
            out[#out + 1] = string.char(b)
            i = i + 1
        end
    end
    local text = table.concat(out)
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    local max_bytes = limit or MAX_MSG_BYTES
    if #text > max_bytes then
        local prefix_limit = math.max(0, max_bytes - #ELLIPSIS)
        text = utf8_safe_prefix(text, prefix_limit) .. ELLIPSIS
    end
    return text
end

---@param input any
---@return string
local function sanitize_app(input)
    if type(input) == "string" and #input >= 1 and #input <= MAX_APP_LEN and input:match("^[A-Za-z0-9_.+-]+$") then
        return input
    end
    return DEFAULT_APP
end

---@param text string?
---@return string
local function first_line(text)
    if type(text) ~= "string" then
        return ""
    end
    return text:match("^[^\r\n]*") or ""
end

---@param text string
---@return string
local function b64(text)
    return vim.base64.encode(text)
end

---@return pi.TerminalStatusConfig
local function read_config()
    local options = Config.options
    local raw = type(options) == "table" and rawget(options, "terminal_status") or nil
    if type(raw) ~= "table" then
        return {
            enabled = true,
            app = DEFAULT_APP,
            tmux = true,
            wezterm = true,
        }
    end
    return {
        enabled = raw.enabled ~= false,
        app = sanitize_app(raw.app),
        tmux = raw.tmux ~= false,
        wezterm = raw.wezterm ~= false,
    }
end

---@return table<string, string|nil>
local function get_env()
    return injected_env or vim.env
end

---@param value string?
---@return boolean
local function nonempty(value)
    return type(value) == "string" and value ~= ""
end

---@param seq string
---@return nil
local function default_writer(seq)
    if #vim.api.nvim_list_uis() == 0 then
        return
    end
    local ok_handle, handle = pcall(vim.uv.guess_handle, 1)
    if not ok_handle or handle ~= "tty" then
        return
    end
    pcall(function()
        io.stdout:write(seq)
        io.stdout:flush()
    end)
end

---@param args string[]
---@param opts { sync: boolean }
---@return nil
local function default_tmux_runner(args, opts)
    if opts and opts.sync then
        pcall(vim.fn.system, args)
    else
        pcall(vim.system, args, {}, function() end)
    end
end

---@return pi.TerminalStatusWriter
local function writer()
    return injected_writer or default_writer
end

---@return pi.TerminalStatusTmuxRunner
local function tmux_runner()
    return injected_tmux_runner or default_tmux_runner
end

---@return pi.Session[]
local function live_sessions()
    local ok, manager = pcall(require, "pi.sessions.manager")
    if not ok or type(manager) ~= "table" then
        return {}
    end
    local list_fn = manager.list_all or manager.list
    if type(list_fn) ~= "function" then
        return {}
    end
    local ok_list, sessions = pcall(list_fn)
    if ok_list and type(sessions) == "table" then
        return sessions
    end
    return {}
end

---@return table?
local function attention_state()
    local ok, attention = pcall(require, "pi.attention")
    if not ok or type(attention) ~= "table" or type(attention.state) ~= "function" then
        return nil
    end
    local ok_state, state = pcall(attention.state)
    if ok_state and type(state) == "table" then
        return state
    end
    return nil
end

---@param kinds table?
---@param name string
---@return integer
local function kind_count(kinds, name)
    if type(kinds) ~= "table" then
        return 0
    end
    local value = kinds[name]
    if type(value) == "number" and value > 0 then
        return value
    end
    return 0
end

---@param session pi.Session
---@return boolean
local function chat_focused(session)
    local chat = session.chat
    if not chat or type(chat.has_focus) ~= "function" then
        return false
    end
    local ok, focused = pcall(chat.has_focus, chat)
    return ok and focused == true
end

---@param session pi.Session
---@return boolean
local function looking_at(session)
    if not session.chat then
        return false
    end
    if session.tab == nil then
        return false
    end
    local ok, current_tab = pcall(vim.api.nvim_get_current_tabpage)
    if not ok or session.tab ~= current_tab then
        return false
    end
    return chat_focused(session)
end

---@param chat any
---@return boolean
local function chat_busy(chat)
    if type(chat) ~= "table" then
        return false
    end
    local history = chat._history
    if type(history) == "table" and history._replaying then
        return false
    end
    if type(chat.is_compacting) == "function" then
        local ok, active = pcall(chat.is_compacting, chat)
        if ok and active then
            return true
        end
    end
    if type(chat.is_retrying) == "function" then
        local ok, active = pcall(chat.is_retrying, chat)
        if ok and active then
            return true
        end
    end
    if type(chat.is_streaming) == "function" then
        local ok, active = pcall(chat.is_streaming, chat)
        if ok and active then
            return true
        end
    end
    return false
end

---@param session pi.Session
---@return boolean
local function session_busy(session)
    if session._detached_busy or session._detached_compacting or session._detached_retrying then
        return true
    end
    return chat_busy(session.chat)
end

---@param report pi.TerminalStatusReport
---@return string
local function report_key(report)
    return table.concat({
        report.state or "",
        report.kind or "",
        report.msg or "",
        report.app or "",
    }, "|")
end

---@param report pi.TerminalStatusReport
---@return string
local function encode(report)
    local state = report.state or "idle"
    if state == "clear" then
        return OSC_7501 .. "state=clear" .. ST
    end
    local app = sanitize_app(report.app)
    local msg = sanitize_text(report.msg or "", MAX_MSG_BYTES)
    local fields = { "state=" .. state }
    if state == "blocked" and nonempty(report.kind) then
        fields[#fields + 1] = "kind=" .. report.kind
    end
    fields[#fields + 1] = "app=" .. app
    fields[#fields + 1] = "msg=" .. b64(msg)
    return OSC_7501 .. table.concat(fields, ":") .. ST
end

---@param report pi.TerminalStatusReport
---@param env table<string, string|nil>
---@return string
local function wezterm_oscs(report, env)
    local is_wezterm = nonempty(env.WEZTERM_PANE) or nonempty(env.WEZTERM_EXECUTABLE) or env.TERM_PROGRAM == "WezTerm"
    if not is_wezterm then
        return ""
    end
    local kind = report.state == "blocked" and (report.kind or "") or ""
    local msg = report.msg or ""
    return OSC_1337
        .. "pi_status="
        .. b64(report.state or "")
        .. ST
        .. OSC_1337
        .. "pi_kind="
        .. b64(kind)
        .. ST
        .. OSC_1337
        .. "pi_msg="
        .. b64(msg)
        .. ST
end

---@param inner string
---@return string
local function tmux_wrap(inner)
    return ESC .. "Ptmux;" .. (inner:gsub(ESC, ESC .. ESC)) .. ST
end

---@param report pi.TerminalStatusReport
---@param cfg pi.TerminalStatusConfig
---@param env table<string, string|nil>
---@return nil
local function write_payload(report, cfg, env)
    local raw = encode(report)
    local wz = cfg.wezterm ~= false and wezterm_oscs(report, env) or ""
    local in_tmux = nonempty(env.TMUX)
    local payload
    if in_tmux then
        local nested_nvim = nonempty(env.NVIM) or nonempty(env.VIM_TERMINAL)
        if nested_nvim then
            payload = raw
        elseif cfg.tmux ~= false then
            payload = raw .. tmux_wrap(raw .. wz)
        else
            payload = raw .. wz
        end
    else
        payload = raw .. wz
    end
    pcall(writer(), payload)
end

---@param option string
---@param value string?
---@return string[]
local function tmux_set_args(option, value)
    if nonempty(value) then
        return { "set-option", "-p", "-t", "@PANE@", option, value }
    end
    return { "set-option", "-p", "-u", "-t", "@PANE@", option }
end

---@param report pi.TerminalStatusReport
---@param app string
---@param pane string
---@return string[]
local function build_tmux_args(report, app, pane)
    local args = { "tmux" }
    local command_count = 0
    local function append(command)
        if command_count > 0 then
            args[#args + 1] = ";"
        end
        command_count = command_count + 1
        for _, part in ipairs(command) do
            args[#args + 1] = part == "@PANE@" and pane or part
        end
    end
    if report.state == "clear" then
        for _, option in ipairs(TMUX_OPTIONS) do
            append(tmux_set_args(option, nil))
        end
        return args
    end
    append(tmux_set_args("@pi_status", report.state))
    append(tmux_set_args("@pi_kind", report.state == "blocked" and report.kind or nil))
    append(tmux_set_args("@pi_msg", report.msg))
    append(tmux_set_args("@pi_app", app))
    return args
end

---@param report pi.TerminalStatusReport
---@param cfg pi.TerminalStatusConfig
---@param env table<string, string|nil>
---@param sync boolean
---@return nil
local function update_tmux_options(report, cfg, env, sync)
    if cfg.tmux == false and not sync then
        return
    end
    if not nonempty(env.TMUX) then
        return
    end
    local pane = env.TMUX_PANE or ""
    if not nonempty(pane) then
        return
    end
    local args = build_tmux_args(report, sanitize_app(report.app or cfg.app or DEFAULT_APP), pane)
    pcall(tmux_runner(), args, { sync = sync })
    tmux_touched = true
end

---@param sessions pi.Session[]
---@return pi.TerminalStatusReport
local function snapshot_from_sessions(sessions)
    local cfg = read_config()
    if #sessions == 0 then
        return { state = "clear" }
    end

    local attention = attention_state()
    if attention and type(attention.total_count) == "number" and attention.total_count > 0 then
        local total = attention.total_count
        local kinds = attention.kinds
        local kind ---@type pi.TerminalStatusKind
        if kind_count(kinds, "diff") + kind_count(kinds, "confirm") > 0 then
            kind = "permission"
        else
            kind = "question"
        end
        local msg
        if total > 1 then
            msg = "Agent needs input (" .. tostring(total) .. " pending) — :PiAttention"
        elseif kind == "permission" then
            if kind_count(kinds, "confirm") > 0 then
                msg = "Agent needs confirmation — :PiAttention"
            elseif kind_count(kinds, "diff") > 0 then
                msg = "Agent needs diff review — :PiAttention"
            else
                msg = "Agent needs confirmation — :PiAttention"
            end
        else
            local label = "input"
            if kind_count(kinds, "ask") > 0 then
                label = "answers to questions"
            elseif kind_count(kinds, "select") > 0 then
                label = "selection"
            elseif kind_count(kinds, "input") > 0 then
                label = "input"
            elseif kind_count(kinds, "editor") > 0 then
                label = "editor input"
            end
            msg = "Agent needs " .. label .. " — :PiAttention"
        end
        return {
            state = "blocked",
            kind = kind,
            msg = sanitize_text(msg, MAX_MSG_BYTES),
            app = cfg.app,
        }
    end

    local has_error = false
    local error_message = nil ---@type string?
    for _, session in ipairs(sessions) do
        if session.parent_id == nil then
            local entry = unseen[session]
            if entry and entry.kind == "error" then
                has_error = true
                error_message = entry.message
                break
            end
        end
    end
    if has_error then
        local line = sanitize_text(first_line(error_message), MAX_ERROR_BYTES)
        local msg = "Agent failed"
        if line ~= "" then
            msg = "Agent failed: " .. line
        end
        return {
            state = "error",
            msg = sanitize_text(msg, MAX_MSG_BYTES),
            app = cfg.app,
        }
    end

    for _, session in ipairs(sessions) do
        if session.parent_id == nil then
            local entry = unseen[session]
            if entry and entry.kind == "done" then
                return {
                    state = "done",
                    msg = "Agent finished — waiting for your input",
                    app = cfg.app,
                }
            end
        end
    end

    for _, session in ipairs(sessions) do
        if session_busy(session) then
            return {
                state = "working",
                msg = "Agent is working",
                app = cfg.app,
            }
        end
    end

    return {
        state = "idle",
        msg = "Idle",
        app = cfg.app,
    }
end

---@return pi.TerminalStatusReport
function M.snapshot()
    return snapshot_from_sessions(live_sessions())
end

---@param report pi.TerminalStatusReport
---@return string
function M._encode(report)
    return encode(report)
end

---@return pi.TerminalStatusReport
function M.refresh()
    local report = M.snapshot()
    if shutting_down then
        return report
    end
    local cfg = read_config()
    if not cfg.enabled then
        return report
    end
    if report.state == "clear" and not emitted_any then
        return report
    end
    local key = report_key(report)
    if key == last_key then
        return report
    end
    last_key = key
    last_state = report.state
    emitted_any = true
    local env = get_env()
    write_payload(report, cfg, env)
    update_tmux_options(report, cfg, env, false)
    return report
end

--- Coalesce repeated refresh requests into one scheduled `M.refresh()`.
---@return nil
function M.schedule()
    if schedule_pending or shutting_down then
        return
    end
    schedule_pending = true
    local token = generation
    vim.schedule(function()
        if token ~= generation then
            return
        end
        schedule_pending = false
        if shutting_down then
            return
        end
        M.refresh()
    end)
end

---@param session pi.Session
---@return nil
function M.on_run_start(session)
    unseen[session] = nil
    M.schedule()
end

---@param session pi.Session
---@param info? { aborted?: boolean, error?: boolean, error_message?: string }
---@return nil
function M.on_run_settle(session, info)
    info = info or {}
    unseen[session] = nil
    if session.parent_id == nil and not info.aborted then
        if info.error then
            unseen[session] = { kind = "error", message = info.error_message }
        elseif not looking_at(session) then
            unseen[session] = { kind = "done" }
        end
    end
    M.schedule()
end

--- Clear unseen flags for the current tab's session on focus changes.
---@param event? string "TabEnter" clears on tab entry; anything else requires chat focus
---@return nil
function M._on_focus_change(event)
    if next(unseen) == nil then
        return
    end
    local ok, current_tab = pcall(vim.api.nvim_get_current_tabpage)
    if not ok then
        return
    end
    local changed = false
    for session in pairs(unseen) do
        if session.tab ~= nil and session.tab == current_tab then
            if event == "TabEnter" or chat_focused(session) then
                unseen[session] = nil
                changed = true
            end
        end
    end
    if changed then
        M.schedule()
    end
end

--- Emit a final clear report and synchronously clear tmux pane options.
---@return nil
function M.shutdown()
    if shutting_down then
        return
    end
    shutting_down = true
    local cfg = read_config()
    local env = get_env()
    if emitted_any and last_state ~= "clear" then
        local report = { state = "clear" }
        last_key = report_key(report)
        last_state = "clear"
        write_payload(report, cfg, env)
    end
    if tmux_touched then
        local clear_cfg = {
            enabled = cfg.enabled,
            app = cfg.app,
            tmux = true,
            wezterm = cfg.wezterm,
        }
        update_tmux_options({ state = "clear" }, clear_cfg, env, true)
        tmux_touched = false
    end
end

--- Install the focus and shutdown autocmds. Idempotent and I/O-free.
---@return nil
function M.setup_autocmds()
    if autocmds_set then
        return
    end
    autocmds_set = true
    augroup_id = vim.api.nvim_create_augroup(AUGROUP_NAME, { clear = true })
    vim.api.nvim_create_autocmd("TabEnter", {
        group = augroup_id,
        callback = function()
            M._on_focus_change("TabEnter")
        end,
    })
    vim.api.nvim_create_autocmd("WinEnter", {
        group = augroup_id,
        callback = function()
            M._on_focus_change("WinEnter")
        end,
    })
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = augroup_id,
        callback = function()
            M.shutdown()
        end,
    })
end

---@param fn? pi.TerminalStatusWriter
---@return nil
function M._set_writer(fn)
    injected_writer = fn
end

---@param fn? pi.TerminalStatusTmuxRunner
---@return nil
function M._set_tmux_runner(fn)
    injected_tmux_runner = fn
end

---@param env? table<string, string|nil>
---@return nil
function M._set_env(env)
    injected_env = env
end

--- Reset all module state (tests).
---@return nil
function M._reset()
    generation = generation + 1
    schedule_pending = false
    shutting_down = false
    unseen = setmetatable({}, { __mode = "k" })
    last_key = nil
    last_state = nil
    emitted_any = false
    tmux_touched = false
    injected_writer = nil
    injected_tmux_runner = nil
    injected_env = nil
    if augroup_id then
        pcall(vim.api.nvim_del_augroup_by_id, augroup_id)
        augroup_id = nil
    end
    autocmds_set = false
end

return M
