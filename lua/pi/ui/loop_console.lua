--- Loop Console — a centered, read-oriented overview of the current session's
--- timed loops: active loops, history-only closed loops, recent rounds
--- (openable read-only via `pi.ui.subsession_viewer.open_round`) and recent
--- history events. Loaded lazily by `:PiLoop console` / the Loops panel.

local M = {}

local uv = vim.uv or vim.loop
local ns = vim.api.nvim_create_namespace("pi-loop-console")
local augroup = vim.api.nvim_create_augroup("PiLoopConsole", { clear = true })

---@class pi.LoopConsoleTarget
---@field loop_id string
---@field round? table

---@type integer?
local win = nil
---@type integer?
local buf = nil
---@type pi.Session?
local session = nil
---@type fun()?
local unsubscribe = nil
---@type boolean
local refresh_scheduled = false
---@type integer
local generation = 0
---@type table<integer, pi.LoopConsoleTarget>
local line_targets = {}
---@type table<string, table[]>
local rendered_rounds = {}
---@type table<string, table>
local rendered_loops = {}
---@type integer?
local help_win = nil
---@type integer?
local help_buf = nil

local FOOTER = "q close · o open round · R refresh · p pause/resume · e run now · x stop · n new loop · ? help"

local HELP_LINES = {
    "q, <Esc>   close",
    "R          refresh",
    "o, <CR>    open the round under the cursor (read-only)",
    "p          pause / resume the loop under the cursor",
    "e          run the loop under the cursor once now",
    "x          stop the loop (confirms; current round continues)",
    "n          new loop (Loop Builder form)",
    "?          toggle this help",
}

---@param level "info"|"warn"|"error"
---@param msg string
local function notify(level, msg)
    local ok, Notify = pcall(require, "pi.notify")
    if ok and type(Notify) == "table" and type(Notify[level]) == "function" then
        if pcall(Notify[level], msg) then
            return
        end
    end
    local levels = { info = vim.log.levels.INFO, warn = vim.log.levels.WARN, error = vim.log.levels.ERROR }
    pcall(vim.notify, msg, levels[level] or vim.log.levels.INFO)
end

---@return table?
local function loop_api()
    local ok, Loop = pcall(require, "pi.loop")
    if ok and type(Loop) == "table" then
        return Loop
    end
    return nil
end

---@return table
local function presenter()
    local ok, P = pcall(require, "pi.loop_present")
    if ok and type(P) == "table" then
        return P
    end
    return {}
end

---@param text any
---@return string
local function sanitize_text(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    text = text:gsub("[\r\n]+", " "):gsub("\t", " ")
    return (text:gsub("[%z\1-\8\11\12\14-\31]", ""))
end

---@param ms any
---@return string
local function format_duration(ms)
    local P = presenter()
    if type(P.format_duration) == "function" then
        local ok, out = pcall(P.format_duration, ms)
        if ok and type(out) == "string" then
            return out
        end
    end
    local n = tonumber(ms) or 0
    if n < 60000 then
        return string.format("%ds", math.floor(math.max(0, n) / 1000))
    end
    return string.format("%dm", math.floor(n / 60000))
end

---@param text any
---@return string
local function title_from_prompt(text)
    local P = presenter()
    if type(P.title_from_prompt) == "function" then
        local ok, out = pcall(P.title_from_prompt, text, 48)
        if ok and type(out) == "string" and out ~= "" then
            return out
        end
    end
    return sanitize_text(text)
end

---@param status any
---@return string
local function status_label(status)
    local P = presenter()
    if type(P.status_label) == "function" then
        local ok, out = pcall(P.status_label, status)
        if ok and type(out) == "string" and out ~= "" then
            return out
        end
    end
    if status == "completed" or status == "finished" then
        return "finished"
    end
    return sanitize_text(status or "unknown")
end

---@return pi.Session?
local function resolve_session()
    local ok, Sessions = pcall(require, "pi.sessions.manager")
    if not ok or type(Sessions) ~= "table" then
        return nil
    end
    if type(Sessions.get_for_tab) == "function" then
        local tab_ok, s = pcall(Sessions.get_for_tab, vim.api.nvim_get_current_tabpage())
        if tab_ok and s ~= nil then
            return s
        end
    end
    if type(Sessions.get) == "function" then
        local got_ok, s = pcall(Sessions.get)
        if got_ok and s ~= nil then
            return s
        end
    end
    return nil
end

---@return integer
local function now_ms()
    local Loop = loop_api()
    if Loop and type(Loop.now_ms) == "function" then
        local ok, value = pcall(Loop.now_ms)
        if ok and type(value) == "number" then
            return math.floor(value)
        end
    end
    return math.floor(uv.hrtime() / 1e6)
end

---@param target_session pi.Session
---@return table[]
local function fetch_loops(target_session)
    local Loop = loop_api()
    if not Loop or type(Loop.list) ~= "function" then
        return {}
    end
    local ok, list = pcall(Loop.list, target_session)
    if ok and type(list) == "table" then
        return list
    end
    return {}
end

---@param target_session pi.Session
---@return table
local function fetch_history(target_session)
    local Loop = loop_api()
    if Loop and type(Loop.history) == "function" then
        local ok, history = pcall(Loop.history, target_session)
        if ok and type(history) == "table" then
            return {
                loops = type(history.loops) == "table" and history.loops or {},
                rounds = type(history.rounds) == "table" and history.rounds or {},
                events = type(history.events) == "table" and history.events or {},
            }
        end
    end
    return { loops = {}, rounds = {}, events = {} }
end

---@param target_session pi.Session
---@param loop_id string
---@param history table
---@return table[]
local function fetch_rounds(target_session, loop_id, history)
    local Loop = loop_api()
    if Loop and type(Loop.rounds) == "function" then
        local ok, rounds = pcall(Loop.rounds, target_session, loop_id)
        if ok and type(rounds) == "table" and #rounds > 0 then
            return rounds
        end
    end
    local from_history = history and type(history.rounds) == "table" and history.rounds[loop_id] or nil
    if type(from_history) == "table" then
        return from_history
    end
    return {}
end

---@param loop table
---@return table?
local function round_from_snapshot(loop)
    local id = type(loop) == "table" and loop.round_session_id or nil
    local file = type(loop) == "table" and loop.round_session_file or nil
    local status = type(loop) == "table" and loop.round_status or nil
    if
        (type(id) ~= "string" or id == "")
        and (type(file) ~= "string" or file == "")
        and (type(status) ~= "string" or status == "")
    then
        return nil
    end
    if type(status) ~= "string" or status == "" then
        status = loop.state == "running" and "running" or "completed"
    end
    return {
        loop_id = loop.id,
        iteration = tonumber(loop.iterations) or 0,
        status = status,
        round_session_id = id,
        round_session_file = file,
        title = loop.title,
        started_at = loop.last_started_at,
        settled_at = loop.last_settled_at,
    }
end

---@param loop table
---@param meta? table
---@return string
local function loop_title(loop, meta)
    if type(loop) == "table" and type(loop.title) == "string" and loop.title ~= "" then
        return sanitize_text(loop.title)
    end
    if type(meta) == "table" and type(meta.title) == "string" and meta.title ~= "" then
        return sanitize_text(meta.title)
    end
    if type(loop) == "table" and type(loop.prompt) == "string" and loop.prompt ~= "" then
        return sanitize_text(title_from_prompt(loop.prompt))
    end
    return type(loop) == "table" and sanitize_text(loop.id or "loop") or "loop"
end

---@param loop table
---@return string, string
local function loop_dot(loop)
    local failures = tonumber(type(loop) == "table" and loop.consecutive_failures or 0) or 0
    local state = type(loop) == "table" and loop.state or "waiting"
    if failures > 0 and state ~= "running" then
        return "✗", "PiLoopsListFailure"
    end
    if state == "running" then
        return "●", "PiLoopsListRunning"
    end
    if state == "waiting" then
        return "○", "PiLoopsListWaiting"
    end
    return "◌", "PiLoopsListPaused"
end

---@class pi.LoopConsoleRender
---@field lines string[]
---@field chunks table<integer, [integer, integer, string][]>
---@field targets table<integer, pi.LoopConsoleTarget>

---@param text any
---@param opts? { hl?: string, chunks?: [integer, integer, string][], target?: pi.LoopConsoleTarget }
---@return integer line_index
local function add_line(render, text, opts)
    local line = sanitize_text(text)
    render.lines[#render.lines + 1] = line
    local index = #render.lines
    opts = opts or {}
    if opts.target then
        render.targets[index] = opts.target
    end
    local chunks = opts.chunks
    if not chunks and opts.hl and #line > 0 then
        chunks = { { 0, #line, opts.hl } }
    end
    if chunks then
        render.chunks[index] = chunks
    end
    return index
end

---@param render pi.LoopConsoleRender
---@param round table
---@param loop_id string
---@param now integer
local function add_round_line(render, round, loop_id, now)
    if type(round) ~= "table" then
        return
    end
    local iteration = tonumber(round.iteration) or 0
    local status = type(round.status) == "string" and round.status or "unknown"
    local duration = tonumber(round.duration_ms)
    if not duration then
        local started = tonumber(round.started_at)
        local settled = tonumber(round.settled_at)
        if started and settled and settled >= started then
            duration = settled - started
        elseif started and status == "running" then
            duration = math.max(0, now - started)
        end
    end
    local duration_text = duration and format_duration(duration) or nil
    local headline = sanitize_text(type(round.headline) == "string" and round.headline or round.excerpt or "")
    local error_text = sanitize_text(round.error or "")
    local prefix = "  "
    local glyph, glyph_hl, label, detail, detail_kind
    if status == "running" then
        glyph, glyph_hl, label = "↻", "PiLoopsListRunning", "running"
    elseif status == "completed" or status == "finished" then
        glyph, glyph_hl, label = "✓", "PiLoopsListRunning", "finished"
        if duration_text then
            label = label .. " in " .. duration_text
        end
        detail, detail_kind = headline, "em"
    elseif status == "failed" then
        glyph, glyph_hl, label = "✗", "PiError", "failed"
        if duration_text then
            label = label .. " after " .. duration_text
        end
        detail = error_text ~= "" and error_text or headline
        detail_kind = error_text ~= "" and "colon" or "em"
    elseif status == "aborted" or status == "interrupted" then
        glyph, glyph_hl, label = "⚠", "PiWarning", status
        if duration_text then
            label = label .. " after " .. duration_text
        end
        detail = error_text ~= "" and error_text or headline
        detail_kind = error_text ~= "" and "colon" or "em"
    else
        glyph, glyph_hl, label = "·", "PiLoopsListDotDim", status_label(status)
        detail, detail_kind = headline, "em"
    end
    local line = prefix .. glyph .. " R" .. tostring(iteration) .. " " .. label
    local chunks = { { #prefix, #prefix + #glyph, glyph_hl } }
    if detail and detail ~= "" then
        local suffix
        if detail_kind == "colon" then
            suffix = ": " .. detail
        elseif status == "failed" or status == "aborted" or status == "interrupted" then
            suffix = " — " .. detail
        else
            suffix = " — " .. detail
        end
        local detail_start = #line
        line = line .. suffix
        if detail_kind == "colon" then
            chunks[#chunks + 1] = { detail_start, #line, status == "failed" and "PiError" or "PiWarning" }
        end
    end
    add_line(render, line, { chunks = chunks, target = { loop_id = loop_id, round = round } })
end

---@param render pi.LoopConsoleRender
---@param loop table
---@param rounds table[]
---@param history table
---@param now integer
---@param active boolean
local function add_loop_block(render, loop, rounds, history, now, active)
    local id = sanitize_text(loop.id or "?")
    local meta = type(history.loops) == "table" and history.loops[id] or nil
    local title = loop_title(loop, meta)
    local context = type(loop.context) == "string" and loop.context ~= "" and loop.context
        or (type(meta) == "table" and type(meta.context) == "string" and meta.context)
        or "reuse"
    local iterations = tonumber(loop.iterations) or 0
    local max = tonumber(loop.max_iterations)
    local iter_text = max and string.format("R%d/%d", iterations, max) or ("R" .. tostring(iterations))
    local dot, dot_hl
    local state_text
    if active then
        dot, dot_hl = loop_dot(loop)
        local state = type(loop.state) == "string" and loop.state or "waiting"
        if state == "running" then
            local started = tonumber(loop.last_started_at) or tonumber(loop.created_at)
            state_text = started and ("running " .. format_duration(math.max(0, now - started))) or "running"
        elseif state == "paused" then
            state_text = "paused"
            if type(loop.paused_reason) == "string" and loop.paused_reason ~= "" then
                state_text = state_text .. " (" .. sanitize_text(loop.paused_reason) .. ")"
            end
        else
            local due = tonumber(loop.next_due_at)
            if due then
                state_text = due <= now and "waiting due now" or ("waiting next in " .. format_duration(due - now))
            else
                state_text = "waiting"
            end
        end
    else
        dot, dot_hl = "◌", "PiLoopsListDotDim"
        local reason = type(meta) == "table"
                and type(meta.close_reason) == "string"
                and meta.close_reason ~= ""
                and meta.close_reason
            or (type(meta) == "table" and type(meta.state) == "string" and meta.state ~= "" and meta.state)
            or "closed"
        state_text = "closed: " .. sanitize_text(reason)
    end
    local prefix = dot .. " "
    local sep = " · "
    local line = prefix .. title .. sep .. context .. sep .. iter_text .. sep .. state_text .. sep .. "id=" .. id
    local chunks = { { 0, #dot, dot_hl } }
    local meta_start = #prefix + #title + #sep
    if #line > meta_start then
        chunks[#chunks + 1] = { meta_start, #line, "PiLoopsListDotDim" }
    end
    add_line(render, line, { chunks = chunks, target = { loop_id = id } })

    local shown_running = nil
    if active and (loop.state == "running" or loop.round_status == "running") then
        local running = nil
        for _, round in ipairs(rounds) do
            if type(round) == "table" and round.status == "running" then
                running = round
                break
            end
        end
        running = running
            or round_from_snapshot(loop)
            or {
                loop_id = id,
                iteration = iterations,
                status = "running",
                title = title,
                round_session_id = loop.round_session_id,
                round_session_file = loop.round_session_file,
                started_at = loop.last_started_at,
            }
        if type(running.iteration) ~= "number" then
            running.iteration = iterations
        end
        add_round_line(render, running, id, now)
        shown_running = running
    end
    local listed = 0
    for _, round in ipairs(rounds) do
        local skip = shown_running ~= nil
            and type(round) == "table"
            and round.status == "running"
            and tonumber(round.iteration) == tonumber(shown_running.iteration)
        if not skip and listed < 10 then
            add_round_line(render, round, id, now)
            listed = listed + 1
        end
    end
    if not shown_running and #rounds == 0 then
        local snap = round_from_snapshot(loop)
        if snap then
            add_round_line(render, snap, id, now)
        end
    end

    local events = type(history.events) == "table" and history.events[id] or nil
    if type(events) == "table" then
        local first = math.max(1, #events - 2)
        for i = first, #events do
            local ev = events[i]
            local message = type(ev) == "table" and sanitize_text(ev.message or "") or sanitize_text(ev)
            if message ~= "" then
                add_line(render, "  · " .. message, {
                    chunks = { { 0, 4, "PiLoopsListDotDim" } },
                    target = { loop_id = id },
                })
            end
        end
    end
end

---@param target_session pi.Session
---@return pi.LoopConsoleRender
local function build_render(target_session)
    local render = { lines = {}, chunks = {}, targets = {} }
    local now = now_ms()
    local loops = fetch_loops(target_session)
    local history = fetch_history(target_session)
    local session_title = target_session.title or target_session.name or target_session.id or "session"
    local cwd = type(target_session.cwd) == "string" and target_session.cwd or ""
    add_line(render, "Loop Console · " .. sanitize_text(session_title), { hl = "PiPanelTitle" })
    add_line(render, "cwd: " .. sanitize_text(cwd), { hl = "PiLoopsListDotDim" })
    add_line(render, "")

    rendered_rounds = {}
    rendered_loops = {}
    local active_ids = {}
    local active_list = {}
    for _, loop in ipairs(loops) do
        if type(loop) == "table" and type(loop.id) == "string" and loop.id ~= "" and not active_ids[loop.id] then
            active_ids[loop.id] = true
            active_list[#active_list + 1] = loop
        end
    end

    local closed_ids = {}
    local seen_closed = {}
    local function consider(id)
        if type(id) == "string" and id ~= "" and not active_ids[id] and not seen_closed[id] then
            seen_closed[id] = true
            closed_ids[#closed_ids + 1] = id
        end
    end
    for id in pairs(history.loops) do
        consider(id)
    end
    for id in pairs(history.rounds) do
        consider(id)
    end
    for id in pairs(history.events) do
        consider(id)
    end
    table.sort(closed_ids, function(a, b)
        local ma = history.loops[a] or {}
        local mb = history.loops[b] or {}
        local ca = tonumber(ma.closed_at) or tonumber(ma.created_at) or 0
        local cb = tonumber(mb.closed_at) or tonumber(mb.created_at) or 0
        if ca ~= cb then
            return ca > cb
        end
        return a < b
    end)

    if #active_list == 0 and #closed_ids == 0 then
        add_line(render, "No loops in this session", { hl = "Normal" })
        add_line(render, "Press n to create a loop, or run /loop <interval> <prompt>.", { hl = "PiLoopsListDotDim" })
    else
        for _, loop in ipairs(active_list) do
            local id = loop.id
            local rounds = fetch_rounds(target_session, id, history)
            rendered_rounds[id] = rounds
            rendered_loops[id] = loop
            add_loop_block(render, loop, rounds, history, now, true)
            add_line(render, "")
        end
        for _, id in ipairs(closed_ids) do
            local meta = type(history.loops) == "table" and history.loops[id] or {}
            local rounds = fetch_rounds(target_session, id, history)
            rendered_rounds[id] = rounds
            local closed_loop = {
                id = id,
                title = (type(meta.title) == "string" and meta.title ~= "") and meta.title
                    or (rounds[1] and rounds[1].title)
                    or id,
                context = type(meta.context) == "string" and meta.context or "reuse",
                iterations = (rounds[1] and tonumber(rounds[1].iteration)) or tonumber(meta.iterations) or 0,
                max_iterations = tonumber(meta.max_iterations),
            }
            add_loop_block(render, closed_loop, rounds, history, now, false)
            add_line(render, "")
        end
    end
    add_line(render, FOOTER, { hl = "PiLoopsListDotDim" })
    return render
end

---@return boolean
local function valid_console()
    return win ~= nil and vim.api.nvim_win_is_valid(win) and buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function close_help()
    if help_win and vim.api.nvim_win_is_valid(help_win) then
        pcall(vim.api.nvim_win_close, help_win, true)
    end
    help_win = nil
    if help_buf and vim.api.nvim_buf_is_valid(help_buf) then
        pcall(vim.api.nvim_buf_delete, help_buf, { force = true })
    end
    help_buf = nil
end

---@return boolean
local function render_now()
    if not valid_console() or not session then
        return false
    end
    local ok_build, render = pcall(build_render, session)
    if not ok_build or type(render) ~= "table" then
        notify("warn", "Loop Console render failed: " .. tostring(render))
        return false
    end
    local lines = render.lines
    local targets = render.targets
    local chunks = render.chunks
    local prev = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    local ok, err = pcall(function()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        for lnum, line_chunks in pairs(chunks) do
            for _, chunk in ipairs(line_chunks) do
                pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, chunk[1], {
                    end_col = chunk[2],
                    hl_group = chunk[3],
                    priority = 10,
                })
            end
        end
    end)
    pcall(function()
        vim.bo[buf].modifiable = prev
    end)
    if not ok then
        notify("warn", "Loop Console render failed: " .. tostring(err))
        return false
    end
    line_targets = targets
    if win and vim.api.nvim_win_is_valid(win) then
        local cursor_ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
        if cursor_ok and cursor[1] > math.max(1, #lines) then
            pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, #lines), 0 })
        end
    end
    return true
end

---@return pi.LoopConsoleTarget?
local function target_under_cursor()
    if not valid_console() then
        return nil
    end
    local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    if not ok or type(cursor) ~= "table" then
        return nil
    end
    return line_targets[cursor[1]]
end

---@param loop_id string
---@return table?
local function active_loop(loop_id)
    if rendered_loops[loop_id] then
        return rendered_loops[loop_id]
    end
    for _, loop in ipairs(fetch_loops(session)) do
        if type(loop) == "table" and loop.id == loop_id then
            rendered_loops[loop_id] = loop
            return loop
        end
    end
    return nil
end

---@param loop_id string
---@return table?
local function latest_round(loop_id)
    local rounds = rendered_rounds[loop_id]
    if type(rounds) == "table" and type(rounds[1]) == "table" then
        return rounds[1]
    end
    local fresh = session and fetch_rounds(session, loop_id, fetch_history(session)) or {}
    if type(fresh) == "table" and type(fresh[1]) == "table" then
        return fresh[1]
    end
    local loop = active_loop(loop_id)
    if loop then
        return round_from_snapshot(loop)
    end
    return nil
end

---@param round table
---@return boolean
local function open_round_viewer(round)
    local ok, Viewer = pcall(require, "pi.ui.subsession_viewer")
    if not ok or type(Viewer) ~= "table" or type(Viewer.open_round) ~= "function" then
        notify("warn", "Subsession viewer unavailable")
        return false
    end
    local opts = { cwd = session and session.cwd or nil }
    local call_ok, result = pcall(Viewer.open_round, round, opts)
    if not call_ok then
        notify("warn", "Failed to open loop round: " .. tostring(result))
        return false
    end
    return result ~= false
end

local function open_round_at_cursor()
    local target = target_under_cursor()
    if not target then
        notify("info", "No loop on this line")
        return
    end
    local round = target.round or latest_round(target.loop_id)
    if not round then
        notify("info", "No round to open for loop " .. tostring(target.loop_id))
        return
    end
    open_round_viewer(round)
end

---@param name string
---@param loop_id string
---@return boolean
local function invoke_action(name, loop_id)
    local Loop = loop_api()
    if not Loop or type(Loop[name]) ~= "function" then
        notify("warn", "Loop control is unavailable")
        return false
    end
    local ok, res, err = pcall(Loop[name], session, loop_id)
    if not ok then
        notify("error", tostring(res))
        return false
    end
    if err then
        notify("warn", tostring(err))
        return false
    end
    return res ~= nil and res ~= false
end

local function toggle_pause()
    local target = target_under_cursor()
    if not target then
        notify("info", "No loop on this line")
        return
    end
    local loop = active_loop(target.loop_id)
    if not loop then
        notify("info", "Loop is not active")
        return
    end
    local action = loop.state == "paused" and "resume" or "pause"
    if invoke_action(action, target.loop_id) then
        render_now()
    end
end

local function run_now()
    local target = target_under_cursor()
    if not target then
        notify("info", "No loop on this line")
        return
    end
    if invoke_action("run_now", target.loop_id) then
        render_now()
    end
end

local function stop_loop()
    local target = target_under_cursor()
    if not target then
        notify("info", "No loop on this line")
        return
    end
    local choice = vim.fn.confirm(
        "Stop loop " .. tostring(target.loop_id) .. "?\nThe current running round continues.",
        "&Yes\n&No",
        2
    )
    if choice ~= 1 then
        return
    end
    if invoke_action("stop", target.loop_id) then
        render_now()
    end
end

local function new_loop()
    local ok, Form = pcall(require, "pi.ui.loop_form")
    if not ok or type(Form) ~= "table" or type(Form.open) ~= "function" then
        notify("warn", "Loop Builder unavailable")
        return
    end
    local call_ok, result = pcall(Form.open, { session = session })
    if not call_ok then
        notify("error", tostring(result))
    end
end

local function toggle_help()
    if help_win and vim.api.nvim_win_is_valid(help_win) then
        close_help()
        return
    end
    close_help()
    local b = vim.api.nvim_create_buf(false, true)
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = "pi-dialog"
    vim.api.nvim_buf_set_lines(b, 0, -1, false, HELP_LINES)
    vim.bo[b].modifiable = false
    local width = 60
    for _, line in ipairs(HELP_LINES) do
        width = math.max(width, #line + 4)
    end
    width = math.min(width, math.max(1, vim.o.columns - 4))
    local height = #HELP_LINES
    local row = math.max(0, math.floor((vim.o.lines - height) / 2))
    local col = math.max(0, math.floor((vim.o.columns - width) / 2))
    local ok, w = pcall(vim.api.nvim_open_win, b, false, {
        relative = "editor",
        row = row,
        col = col,
        width = width,
        height = height,
        style = "minimal",
        border = "rounded",
        title = " Loop Console help ",
        title_pos = "center",
        focusable = false,
    })
    if not ok or not w then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
        return
    end
    help_win = w
    help_buf = b
end

local function cleanup(close_window)
    generation = generation + 1
    refresh_scheduled = false
    if unsubscribe then
        local fn = unsubscribe
        unsubscribe = nil
        pcall(fn)
    end
    close_help()
    local w, b = win, buf
    win = nil
    buf = nil
    session = nil
    line_targets = {}
    rendered_rounds = {}
    rendered_loops = {}
    if close_window and w and vim.api.nvim_win_is_valid(w) then
        pcall(vim.api.nvim_win_close, w, true)
    end
    if b and vim.api.nvim_buf_is_valid(b) then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
end

local function request_refresh()
    if refresh_scheduled then
        return
    end
    refresh_scheduled = true
    local gen = generation
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        refresh_scheduled = false
        if valid_console() then
            render_now()
        end
    end)
end

local function subscribe(target_session)
    if unsubscribe then
        return
    end
    local Loop = loop_api()
    if not Loop or type(Loop.on_change) ~= "function" then
        return
    end
    local ok, fn = pcall(Loop.on_change, function(changed_session)
        if changed_session ~= nil and target_session ~= nil and changed_session ~= target_session then
            local a = type(changed_session) == "table" and changed_session.id or nil
            local b = type(target_session) == "table" and target_session.id or nil
            if a ~= nil and b ~= nil and a ~= b then
                return
            end
        end
        request_refresh()
    end)
    if ok and type(fn) == "function" then
        unsubscribe = fn
    end
end

---@return { width: integer, height: integer, row: integer, col: integer }
local function geometry()
    local cols = math.max(1, tonumber(vim.o.columns) or 80)
    local lines = math.max(1, tonumber(vim.o.lines) or 24)
    local width = math.max(1, math.min(cols - 4, math.floor(cols * 0.85)))
    local height = math.max(1, math.min(lines - 4, math.floor(lines * 0.8)))
    return {
        width = width,
        height = height,
        row = math.max(0, math.floor((lines - height) / 2)),
        col = math.max(0, math.floor((cols - width) / 2)),
    }
end

---@param b integer
local function setup_keymaps(b)
    local map_opts = { buffer = b, nowait = true, silent = true }
    ---@param lhs string
    ---@param fn function
    ---@param desc string
    local function map(lhs, fn, desc)
        vim.keymap.set("n", lhs, fn, vim.tbl_extend("force", map_opts, { desc = desc }))
    end
    map("q", function()
        M.close()
    end, "Close the Loop Console")
    map("<Esc>", function()
        M.close()
    end, "Close the Loop Console")
    map("R", function()
        render_now()
    end, "Refresh the Loop Console")
    map("o", open_round_at_cursor, "Open the round under the cursor (read-only)")
    map("<CR>", open_round_at_cursor, "Open the round under the cursor (read-only)")
    map("p", toggle_pause, "Pause / resume the loop under the cursor")
    map("e", run_now, "Run the loop under the cursor once now")
    map("x", stop_loop, "Stop the loop under the cursor (current round continues)")
    map("n", new_loop, "New loop (interactive form)")
    map("?", toggle_help, "Toggle this help")
    map("g?", toggle_help, "Toggle this help")
end

---@param target_session? pi.Session
---@param opts? table
---@return integer?
function M.open(target_session, opts)
    opts = type(opts) == "table" and opts or {}
    local resolved = target_session
    if resolved == nil then
        resolved = resolve_session()
    end
    if resolved == nil then
        notify("warn", "No active session")
        return nil
    end
    if win or buf then
        cleanup(true)
    end
    session = resolved
    generation = generation + 1
    local geo = geometry()
    local b = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, b, "pi://loop-console")
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = "pi-loop-console"
    vim.bo[b].undolevels = -1
    vim.bo[b].modifiable = false
    buf = b
    local ok, w = pcall(vim.api.nvim_open_win, b, true, {
        relative = "editor",
        row = geo.row,
        col = geo.col,
        width = geo.width,
        height = geo.height,
        style = "minimal",
        border = "rounded",
        title = " Loop Console ",
        title_pos = "center",
    })
    if not ok or not w then
        buf = nil
        session = nil
        pcall(vim.api.nvim_buf_delete, b, { force = true })
        notify("warn", "Failed to open Loop Console: " .. tostring(w))
        return nil
    end
    win = w
    local wo_ok = pcall(function()
        vim.wo[w].wrap = true
        vim.wo[w].number = false
        vim.wo[w].relativenumber = false
        vim.wo[w].signcolumn = "no"
        vim.wo[w].foldcolumn = "0"
        vim.wo[w].foldenable = false
        vim.wo[w].list = false
        vim.wo[w].spell = false
        vim.wo[w].cursorline = true
        vim.wo[w].winfixbuf = true
    end)
    if not wo_ok then
        -- window options are best-effort; rendering still works
    end
    setup_keymaps(b)
    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(w),
        once = true,
        desc = "pi: clean up Loop Console window state",
        callback = function()
            if win == w then
                cleanup(false)
            end
        end,
    })
    subscribe(resolved)
    render_now()
    if opts.focus ~= false then
        pcall(vim.api.nvim_set_current_win, w)
    end
    return w
end

---@return boolean
function M.is_open()
    return valid_console()
end

function M.close()
    cleanup(true)
end

function M.toggle()
    if valid_console() then
        M.close()
    else
        M.open()
    end
end

function M._reset()
    cleanup(true)
end

return M
