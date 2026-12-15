-- Benchmark for grouped assistant history rendering.
--
--   nvim --headless -u tests/minimal_init.lua -l scripts/bench/grouped_render.lua [flags]
--
-- Flags:
--   --runs N             timed rounds per measurement group (default 3, median)
--   --quick              small matrix for a fast smoke run (runs default 1)
--   --session <file>     replay a real pi session JSONL (optional; never reads ~/.pi otherwise)
--   --impl <dir>         load `lua/` from another checkout for a paired A/B (same fixtures)
--   --json               print only one JSON line (default prints tables and one JSON line)
--
-- What is measured, always with the SAME deterministic fixture for both
-- `assistant_render = "classic"` and `"grouped"` in one process, alternating
-- their order every round so machine drift cancels out:
--
--   A. replay    — a complete turn replayed event-by-event through History.
--   B. linear    — a single run of N tools (10/20/40/80, each output 30 lines):
--                  per-step times, adjacent growth ratios (a >2.4x jump over a
--                  2x scale step is called a superlinear warning) and a log-log
--                  slope fit.
--   C. expand-all/collapse-all — History:set_blocks_expanded(true) then (false)
--                  after rendering the fixture (whole-buffer expand/collapse,
--                  not toggle_blocks_expanded and not a single-run toggle).
--   D. stream    — K tool_update + thinking_delta events on a collapsed run
--                  vs an expanded run (and the classic flat layout). A
--                  collapsed run must not write the buffer; that is checked and
--                  reported, not assumed. Caveat: each event pair is flushed
--                  immediately via History:_flush_stream(), so absolute times
--                  are an upper bound compared with real 30 ms coalescing; use
--                  the ratios for relative comparison only.
--
-- Drain strategy:
--   * Replay (A, B, session): `vim.schedule` is temporarily replaced with a
--     queue that is drained synchronously after every event (the queued
--     callbacks run in normal context, never in a fast libuv callback), and the
--     30 ms stream flush timer is parked at 60 s for the replay so structural
--     callbacks are the deterministic drain path. No fixed pump(60) per event;
--     restored after every measurement.
--   * Stream (D): each tool_update + thinking_delta pair is followed by the
--     same `History:_flush_stream()` work the timer callback performs, with the
--     queued schedule drained synchronously. This avoids per-event wait() sleep
--     overhead while still exercising the real flush path.
--
-- Structural counters (separate from timing): each mode runs one untimed pass
-- with wrappers around nvim_buf_set_lines, nvim_buf_set_text,
-- nvim_buf_get_lines, nvim_buf_set_extmark, nvim_buf_get_extmarks, vim.diff and
-- nvim_buf_line_count, capturing counts plus buffer line/extmark totals; the
-- timed rounds run WITHOUT wrappers so instrumentation overhead never biases a
-- mode's measured time.
--
-- Noise control: before every timed window `collectgarbage("collect")` runs to
-- reduce GC noise. Every group runs one untimed counted pass per mode, one
-- warmup per mode, then RUNS timed rounds taking the median; each measurement
-- uses a fresh tab id + fresh History + fresh window and cleans up (`h:clear()`,
-- close window, delete buffer). CPU model and /proc/loadavg are printed. No
-- absolute millisecond threshold: this is a local observability tool like
-- `make bench`, not a CI gate; only script errors exit non-zero. Nothing is
-- written to ~/.pi or the repository.

local UV_MS = 1e-6

--- Human-readable output goes to stderr (like `make bench`); stdout carries
--- only the single JSON line, so `--json > out.json` is machine-readable.
local function log(...)
    local parts = {}
    for i = 1, select("#", ...) do
        parts[i] = tostring(select(i, ...))
    end
    io.stderr:write(table.concat(parts, "\t"), "\n")
end

local opts = {
    runs = nil,
    quick = false,
    session = nil,
    impl = nil,
    json = false,
}

local function usage()
    log(
        "usage: nvim --headless -u tests/minimal_init.lua -l scripts/bench/grouped_render.lua "
            .. "[--runs N] [--quick] [--session <path.jsonl>] [--impl <dir>] [--json]"
    )
end

local function fail_arg(msg)
    usage()
    if msg then
        io.stderr:write("grouped_render: " .. msg .. "\n")
    end
    vim.cmd("cq 2")
end

local function parse_args(argv)
    local i = 1
    while i <= #argv do
        local a = argv[i]
        if a == "--runs" then
            local v = argv[i + 1]
            if not v or v == "" then
                fail_arg("--runs requires a value")
            end
            opts.runs = tonumber(v)
            i = i + 2
        elseif a:sub(1, 7) == "--runs=" then
            opts.runs = tonumber(a:sub(8))
            i = i + 1
        elseif a == "--quick" then
            opts.quick = true
            i = i + 1
        elseif a == "--session" then
            opts.session = argv[i + 1]
            if not opts.session or opts.session == "" then
                fail_arg("--session requires a path")
            end
            i = i + 2
        elseif a:sub(1, 10) == "--session=" then
            opts.session = a:sub(11)
            i = i + 1
        elseif a == "--impl" then
            opts.impl = argv[i + 1]
            if not opts.impl or opts.impl == "" then
                fail_arg("--impl requires a directory")
            end
            i = i + 2
        elseif a:sub(1, 7) == "--impl=" then
            opts.impl = a:sub(8)
            i = i + 1
        elseif a == "--json" then
            opts.json = true
            i = i + 1
        else
            i = i + 1
        end
    end
    if opts.runs ~= nil then
        if opts.runs < 1 or opts.runs ~= math.floor(opts.runs) then
            fail_arg("--runs must be a positive integer")
        end
        opts.runs = math.floor(opts.runs)
    end
end

parse_args(arg or {})

local RUNS = opts.runs or (opts.quick and 1 or 3)

--- Repo containing this script: `<root>/scripts/bench/grouped_render.lua`.
local script = debug.getinfo(1, "S").source:gsub("^@", "")
local default_root = vim.fn.fnamemodify(script, ":p:h:h:h")
local root = vim.fn.fnamemodify(default_root, ":p"):gsub("/+$", "")
local impl = vim.fn.fnamemodify(opts.impl or root, ":p"):gsub("/+$", "")
impl = vim.uv.fs_realpath(impl) or impl

-- Neovim's 'runtimepath' Lua loader runs before the `package.path` loader, and
-- `tests/minimal_init.lua` already put the repo root on 'runtimepath' before
-- this script ran (`-u` is sourced first). Prepending the impl tree here, still
-- before any require, is therefore what makes `--impl` load another checkout's
-- `lua/`; `package.path` alone is silently shadowed. Without `--impl` this
-- re-prepends the repo root, so the default keeps loading the repo's `lua/`.
vim.opt.runtimepath:prepend(impl)
package.path = impl .. "/lua/?.lua;" .. impl .. "/lua/?/init.lua;" .. package.path
for name in pairs(package.loaded) do
    if name == "pi" or name:sub(1, 3) == "pi." then
        package.loaded[name] = nil
    end
end

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Render = require("pi.ui.render")

--- Source file a module function was loaded from (debug info, `@` stripped).
---@param fn function
---@return string
local function module_source(fn)
    local info = debug.getinfo(fn, "S")
    return (info and info.source or ""):gsub("^@", "")
end

-- The require above must have resolved inside `impl`; otherwise `--impl` is
-- lying about which tree is measured. Checked on a module function (not
-- `package.searchpath`, which describes the search path rather than what was
-- actually loaded).
local history_source = module_source(History.new)
history_source = vim.uv.fs_realpath(history_source) or history_source
if not vim.startswith(history_source, impl .. "/") then
    io.stderr:write(
        string.format(
            "grouped_render: module check failed: pi.ui.chat.history loaded from %q, expected a file under %q\n",
            history_source,
            impl .. "/"
        )
    )
    vim.cmd("cq 2")
end

-- Small shared utilities -----------------------------------------------------

local function median_value(values)
    local sorted = {}
    for i = 1, #values do
        sorted[i] = values[i]
    end
    table.sort(sorted)
    local n = #sorted
    if n == 0 then
        error("median_value: empty sample set")
    end
    if n % 2 == 1 then
        return sorted[(n + 1) / 2]
    end
    return (sorted[n / 2] + sorted[n / 2 + 1]) / 2
end

local function median_sample(samples)
    if #samples == 0 then
        error("median_sample: empty sample set")
    end
    local sorted = {}
    for i = 1, #samples do
        sorted[i] = samples[i]
    end
    table.sort(sorted, function(a, b)
        return a.ms < b.ms
    end)
    local n = #sorted
    if n % 2 == 1 then
        return sorted[(n + 1) / 2]
    end
    local a = sorted[n / 2]
    local b = sorted[n / 2 + 1]
    local out = {}
    for k, v in pairs(a) do
        out[k] = v
    end
    out.ms = (a.ms + b.ms) / 2
    return out
end

local function machine_model()
    local f = io.open("/proc/cpuinfo", "r")
    if f then
        for line in f:lines() do
            local model = line:match("^model name%s*:%s*(.+)$")
            if model then
                f:close()
                return model
            end
        end
        f:close()
    end
    return vim.uv.os_uname().machine
end

local function load_average()
    local handle = io.open("/proc/loadavg", "r")
    if handle then
        local line = handle:read("*l")
        handle:close()
        local one, five, fifteen = (line or ""):match("^(%S+)%s+(%S+)%s+(%S+)")
        if one then
            return string.format("%s %s %s (1/5/15 min)", one, five, fifteen)
        end
    end
    return "unavailable"
end

local function sorted_keys(t)
    local keys = {}
    for k in pairs(t) do
        keys[#keys + 1] = k
    end
    table.sort(keys)
    return keys
end

local function map_list(t)
    local parts = {}
    for _, k in ipairs(sorted_keys(t)) do
        parts[#parts + 1] = string.format("%s=%d", k, t[k])
    end
    return table.concat(parts, ", ")
end

-- Config + context lifecycle -------------------------------------------------

local function apply_config(mode)
    Config.options.render = { engine = "builtin" }
    Config.options.show_thinking = true
    Config.options.turn_separator = true
    Config.options.turn_stats = true
    Config.options.assistant_render = mode
    pcall(function()
        Render._reset()
    end)
end

local next_tab = 9000

local function new_context(mode)
    apply_config(mode)
    next_tab = next_tab + 1
    local tab = next_tab
    local h = History.new(tab)
    local win = vim.api.nvim_open_win(h:buf(), false, {
        relative = "editor",
        row = 1,
        col = 1,
        width = 100,
        height = 40,
        style = "minimal",
    })
    h:set_win(win)
    -- Drain the user-realign callback scheduled by set_win before timing.
    vim.wait(0)
    return { h = h, win = win, buf = h:buf(), tab = tab }
end

local function close_context(ctx)
    local h = ctx.h
    pcall(function()
        h:clear()
    end)
    if ctx.win and vim.api.nvim_win_is_valid(ctx.win) then
        pcall(vim.api.nvim_win_close, ctx.win, true)
    end
    if ctx.buf and vim.api.nvim_buf_is_valid(ctx.buf) then
        pcall(vim.api.nvim_buf_delete, ctx.buf, { force = true })
    end
end

local function with_sync_schedule(fn)
    local saved = vim.schedule
    local queue = {}
    local draining = false
    local function drain()
        if draining then
            return
        end
        draining = true
        while #queue > 0 do
            local callback = table.remove(queue, 1)
            callback()
        end
        draining = false
    end
    vim.schedule = function(callback)
        queue[#queue + 1] = callback
    end
    local ok, err = pcall(function()
        fn(drain)
    end)
    if ok then
        local drained_ok, drain_err = pcall(drain)
        if not drained_ok then
            ok, err = false, drain_err
        end
    end
    vim.schedule = saved
    if not ok then
        error(err)
    end
end

-- Structural API instrumentation --------------------------------------------

local COUNT_KEYS = {
    { table_name = "api", key = "nvim_buf_set_lines", field = "set_lines" },
    { table_name = "api", key = "nvim_buf_set_text", field = "set_text" },
    { table_name = "api", key = "nvim_buf_get_lines", field = "get_lines" },
    { table_name = "api", key = "nvim_buf_set_extmark", field = "set_extmark" },
    { table_name = "api", key = "nvim_buf_get_extmarks", field = "get_extmarks" },
    { table_name = "vim", key = "diff", field = "diff" },
    { table_name = "api", key = "nvim_buf_line_count", field = "line_count" },
}

local function new_counts()
    local c = {}
    for _, spec in ipairs(COUNT_KEYS) do
        c[spec.field] = 0
    end
    return c
end

local function count_window(fn)
    local counts = new_counts()
    local saved = {}
    for _, spec in ipairs(COUNT_KEYS) do
        local tbl = spec.table_name == "api" and vim.api or vim
        local orig = tbl[spec.key]
        if type(orig) == "function" then
            saved[#saved + 1] = { tbl = tbl, key = spec.key, orig = orig }
            tbl[spec.key] = function(...)
                counts[spec.field] = counts[spec.field] + 1
                return orig(...)
            end
        end
    end
    local ok, err = pcall(fn)
    for i = #saved, 1, -1 do
        saved[i].tbl[saved[i].key] = saved[i].orig
    end
    if not ok then
        error(err)
    end
    return counts
end

--- Pure timing window: no instrumentation, GC collected before start.
local function timed_window(fn)
    collectgarbage("collect")
    local t0 = vim.loop.hrtime()
    fn()
    local t1 = vim.loop.hrtime()
    return (t1 - t0) * UV_MS
end

local function snapshot_metrics(ctx, ms, counts)
    local buf = ctx.buf
    local lines = vim.api.nvim_buf_line_count(buf)
    local marks = vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = false })
    return {
        ms = ms,
        counts = counts,
        buf_lines = lines,
        extmarks = #marks,
    }
end

-- Generic alternating measurement -------------------------------------------

local function combine_counted(timed_sample, counted_sample)
    return {
        ms = timed_sample.ms,
        counts = counted_sample.counts,
        buf_lines = counted_sample.buf_lines,
        extmarks = counted_sample.extmarks,
        hidden_clean = counted_sample.hidden_clean,
    }
end

--- First one untimed instrumented pass per mode (counts/buffer totals), then
--- one warmup per mode, then `runs` pure timed rounds with order reversed on
--- even rounds. Returns a median-time + counted-structure sample per mode key.
local function measure_modes(modes, run_one, runs)
    local counted = {}
    for _, mode in ipairs(modes) do
        counted[mode] = run_one(mode, "count")
    end
    for _, mode in ipairs(modes) do
        run_one(mode, "warmup")
    end
    local samples = {}
    for _, mode in ipairs(modes) do
        samples[mode] = {}
    end
    for round = 1, runs do
        local order = {}
        for i = 1, #modes do
            local idx = round % 2 == 0 and (#modes - i + 1) or i
            order[#order + 1] = modes[idx]
        end
        for _, mode in ipairs(order) do
            local sample = run_one(mode, "timed")
            samples[mode][#samples[mode] + 1] = sample
        end
    end
    local result = {}
    for _, mode in ipairs(modes) do
        result[mode] = combine_counted(median_sample(samples[mode]), counted[mode])
    end
    return result
end

-- Deterministic synthetic fixtures -------------------------------------------

local T0 = 1753386060000

local function txt(s)
    return { content = { { type = "text", text = s } } }
end

local function make_output(tag, nlines, is_error)
    local lines = {}
    for i = 1, nlines do
        if is_error and i == 1 then
            lines[i] = string.format("%s: error: command failed (exit 1)", tag)
        else
            lines[i] = string.format("%s: line %03d deterministic payload [%s]", tag, i, tag)
        end
    end
    return table.concat(lines, "\n")
end

local function make_thinking(chars, idx)
    if chars <= 0 then
        return ""
    end
    local base = string.format("Thinking block %d: refreshToken is read without checking expiry. ", idx or 1)
    local out = {}
    local len = 0
    while len < chars do
        out[#out + 1] = base
        len = len + #base
    end
    return table.concat(out):sub(1, chars)
end

local function make_tool_input(kind, idx)
    if kind == "bash" then
        return { command = string.format("bun test tests/module_%02d_spec.lua", idx) }
    elseif kind == "read" then
        return { path = string.format("src/module_%02d.lua", idx) }
    elseif kind == "grep" then
        return { pattern = string.format("token_%02d", idx), path = "src" }
    elseif kind == "edit" then
        return {
            path = string.format("src/module_%02d.lua", idx),
            edits = {
                {
                    oldText = "local value = compute(input)\nreturn value",
                    newText = "local value = compute(input)\nif not value then return nil end\nreturn value",
                },
                { oldText = "  return next()", newText = "  return next() -- checked" },
            },
        }
    elseif kind == "write" then
        return {
            path = string.format("src/module_%02d.lua", idx),
            content = string.format("-- generated module %02d\nreturn {}\n", idx),
        }
    end
    return { command = string.format("cmd-%02d", idx) }
end

local function make_tool_result(kind, idx, spec, is_error)
    if kind == "edit" then
        if is_error then
            return txt(string.format("error: edit failed in src/module_%02d.lua", idx))
        end
        return txt(string.format("Successfully replaced 2 blocks in src/module_%02d.lua.", idx))
    elseif kind == "write" then
        if is_error then
            return txt(string.format("error: write failed in src/module_%02d.lua", idx))
        end
        return txt(string.format("Wrote %d bytes to src/module_%02d.lua.", 42, idx))
    end
    local result = txt(make_output(kind .. "-" .. idx, spec.output_lines or 30, is_error))
    result.durationMs = 120 + (idx % 7) * 5
    return result
end

local function ev(method, ...)
    return { method = method, args = { ... }, argc = select("#", ...) }
end

-- Canonical turn: 4 assistant messages, 3 thinking blocks, 2 reads, 1 grep,
-- 2 bash (one failing by default), 1 edit, prose splits.
local function build_canonical(spec)
    spec = spec or {}
    local ol = spec.output_lines or 10
    local tc = spec.thinking_chars or 96
    local failures = spec.failures or 1
    local edits = spec.edits or 1
    local events = {}
    local function push(...)
        events[#events + 1] = ev(...)
    end
    local function think(idx)
        push("on_thinking_start")
        push("on_thinking_delta", make_thinking(tc, idx))
        push("on_thinking_end")
    end
    local tool_seq = 0
    local function tool(kind, is_error)
        tool_seq = tool_seq + 1
        local idx = tool_seq
        local id = string.format("%s-%d", kind, idx)
        push("on_tool_start", kind, id, make_tool_input(kind, idx))
        push("on_tool_end", kind, id, make_tool_result(kind, idx, { output_lines = ol }, is_error), is_error)
    end

    push("add_user_message", "Fix the failing auth spec and verify it.", T0, 0)
    push("on_agent_start", T0)
    think(1)
    push("on_text_delta", "I'll look at the failing spec and the auth module first.")
    tool("read", false)
    tool("grep", false)
    tool("read", false)

    push("on_agent_start", T0 + 1000)
    think(2)
    push("on_text_delta", "The middleware reads the token but never checks its expiry.")
    tool("bash", failures > 0)
    for _ = 1, edits do
        tool("edit", false)
    end

    push("on_agent_start", T0 + 2000)
    think(3)
    tool("bash", failures > 1)

    push("on_agent_start", T0 + 3000)
    push("on_text_delta", "Both tests pass now. The middleware rejects expired refresh tokens with a 401.")
    push("on_agent_end", "Completed", { rate = { tokens = 870, secs = 15 } })
    return events,
        {
            name = "canonical-turn",
            turns = 1,
            assistant_messages = 4,
            steps = tool_seq,
            thinking = 3,
            output_lines = ol,
        }
end

-- A single run of N tool calls. No prose between the steps unless
-- `spec.prose_every` is set, so every tool joins the same run.
local function build_single_run(spec)
    spec = spec or {}
    local steps = spec.steps or 20
    local ol = spec.output_lines or 30
    local tc = spec.thinking_chars or 96
    local fail_every = spec.fail_every
    if fail_every == nil then
        fail_every = 10
    end
    local kinds = spec.kinds or { "bash", "bash", "read", "grep", "edit" }
    local events = {}
    local function push(...)
        events[#events + 1] = ev(...)
    end

    push("add_user_message", string.format("Run %d tool steps and report.", steps), T0, 0)
    push("on_agent_start", T0)
    push("on_thinking_start")
    push("on_thinking_delta", make_thinking(tc, 1))
    push("on_thinking_end")
    for i = 1, steps do
        local kind = kinds[(i - 1) % #kinds + 1]
        local is_error = fail_every > 0 and (i % fail_every == 0)
        local id = string.format("%s-%d", kind, i)
        push("on_tool_start", kind, id, make_tool_input(kind, i))
        push("on_tool_end", kind, id, make_tool_result(kind, i, { output_lines = ol }, is_error), is_error)
        if spec.prose_every and spec.prose_every > 0 and i % spec.prose_every == 0 and i < steps then
            push("on_text_delta", string.format("Progress after %d steps.", i))
        end
    end
    push("on_text_delta", "All steps complete.")
    push("on_agent_end", "Completed")
    return events,
        {
            name = spec.name or ("single-run-" .. steps),
            turns = 1,
            steps = steps,
            output_lines = ol,
        }
end

local function build_multi_turn(spec)
    spec = spec or {}
    local turns = spec.turns or 3
    local steps_per_turn = spec.steps_per_turn or 6
    local ol = spec.output_lines or 20
    local tc = spec.thinking_chars or 64
    local fail_every = spec.fail_every
    if fail_every == nil then
        fail_every = 4
    end
    local kinds = spec.kinds or { "bash", "read", "grep", "edit" }
    local events = {}
    local function push(...)
        events[#events + 1] = ev(...)
    end
    local tool_seq = 0
    for turn = 1, turns do
        local ts = T0 + (turn - 1) * 10000
        push("add_user_message", string.format("Turn %d: work through the next slice.", turn), ts, 0)
        push("on_agent_start", ts)
        push("on_thinking_start")
        push("on_thinking_delta", make_thinking(tc, turn))
        push("on_thinking_end")
        for i = 1, steps_per_turn do
            tool_seq = tool_seq + 1
            local kind = kinds[(tool_seq - 1) % #kinds + 1]
            local is_error = fail_every > 0 and (tool_seq % fail_every == 0)
            local id = string.format("%s-%d", kind, tool_seq)
            push("on_tool_start", kind, id, make_tool_input(kind, tool_seq))
            push("on_tool_end", kind, id, make_tool_result(kind, tool_seq, { output_lines = ol }, is_error), is_error)
            if spec.prose_every and spec.prose_every > 0 and i % spec.prose_every == 0 and i < steps_per_turn then
                push("on_text_delta", string.format("Turn %d progress after %d steps.", turn, i))
            end
        end
        push("on_text_delta", string.format("Turn %d finished.", turn))
        push("on_agent_end", "Completed")
    end
    return events,
        {
            name = spec.name or string.format("multi-%dturns-x%d", turns, steps_per_turn),
            turns = turns,
            steps = tool_seq,
            output_lines = ol,
        }
end

-- Setup for scenario D: an open run with completed prefix tools, one running
-- bash block ("live-1") and an active thinking accumulator.
local function build_stream_setup(spec)
    spec = spec or {}
    local prefix = spec.prefix_steps or 4
    local ol = spec.output_lines or 30
    local tc = spec.thinking_chars or 64
    local events = {}
    local function push(...)
        events[#events + 1] = ev(...)
    end

    push("add_user_message", "Stream live updates into a run.", T0, 0)
    push("on_agent_start", T0)
    push("on_thinking_start")
    push("on_thinking_delta", make_thinking(tc, 1))
    push("on_thinking_end")
    local kinds = { "bash", "read", "grep", "edit" }
    for i = 1, prefix do
        local kind = kinds[(i - 1) % #kinds + 1]
        local id = string.format("%s-%d", kind, i)
        push("on_tool_start", kind, id, make_tool_input(kind, i))
        push("on_tool_end", kind, id, make_tool_result(kind, i, { output_lines = ol }, false), false)
    end
    push("on_tool_start", "bash", "live-1", { command = "stream live update target" })
    push("on_thinking_start")
    return events,
        {
            name = string.format("stream-prefix-%d", prefix),
            prefix_steps = prefix,
            output_lines = ol,
        }
end

-- Event driving --------------------------------------------------------------

local function drive_events(h, events, drain)
    for i = 1, #events do
        local e = events[i]
        h[e.method](h, unpack(e.args, 1, e.argc))
        if drain then
            drain()
        end
    end
end

-- Session JSONL parsing ------------------------------------------------------

local function decode_content_text(content)
    if type(content) == "string" then
        return content
    end
    if type(content) ~= "table" then
        return ""
    end
    local parts = {}
    for _, item in ipairs(content) do
        if type(item) == "table" and item.type == "text" and type(item.text) == "string" then
            parts[#parts + 1] = item.text
        elseif type(item) == "string" then
            parts[#parts + 1] = item
        end
    end
    return table.concat(parts, "\n")
end

local function load_session(path)
    local f, err = io.open(path, "r")
    if not f then
        error("session: cannot open " .. tostring(path) .. ": " .. tostring(err))
    end
    local stats = {
        lines = 0,
        messages = 0,
        user_messages = 0,
        assistant_messages = 0,
        tool_calls = 0,
        tool_results = 0,
        thinking = 0,
        text_blocks = 0,
        skipped_entries = 0,
        skipped_lines = 0,
        skipped_blocks = 0,
        parse_errors = 0,
        skipped_entry_types = {},
        skipped_block_types = {},
    }
    local events = {}
    local pending = {}
    local msg_idx = 0
    local function push(...)
        events[#events + 1] = ev(...)
    end
    local function note_skipped_entry(typ)
        stats.skipped_entries = stats.skipped_entries + 1
        local key = tostring(typ or "nil")
        stats.skipped_entry_types[key] = (stats.skipped_entry_types[key] or 0) + 1
    end
    local function note_skipped_block(typ)
        stats.skipped_blocks = stats.skipped_blocks + 1
        local key = tostring(typ or "nil")
        stats.skipped_block_types[key] = (stats.skipped_block_types[key] or 0) + 1
    end
    local function ts_of(obj)
        msg_idx = msg_idx + 1
        if type(obj.timestamp) == "number" then
            return obj.timestamp
        end
        if type(obj.message) == "table" and type(obj.message.timestamp) == "number" then
            return obj.message.timestamp
        end
        return T0 + msg_idx * 1000
    end
    local function push_tool_result(block, ts)
        stats.tool_results = stats.tool_results + 1
        local id = block.toolCallId or block.tool_call_id or block.id
        local pend = id and pending[id] or nil
        local name = block.toolName or block.tool_name or (pend and pend.name) or "unknown"
        local text = decode_content_text(block.content or block.result or "")
        if text == "" and type(block.text) == "string" then
            text = block.text
        end
        local res = txt(text)
        if type(block.durationMs) == "number" then
            res.durationMs = block.durationMs
        end
        local result_opts = {
            replay = true,
            started_at = pend and pend.started_at or ts,
            ended_at = ts,
        }
        push("on_tool_end", name, id or ("result-" .. stats.tool_results), res, block.isError == true, result_opts)
        if id then
            pending[id] = nil
        end
    end

    for line in f:lines() do
        if line:match("%S") then
            stats.lines = stats.lines + 1
            local ok, obj = pcall(vim.json.decode, line)
            if not ok or type(obj) ~= "table" then
                stats.parse_errors = stats.parse_errors + 1
                stats.skipped_lines = stats.skipped_lines + 1
            elseif obj.type ~= "message" then
                note_skipped_entry(obj.type)
            elseif type(obj.message) ~= "table" then
                stats.parse_errors = stats.parse_errors + 1
                stats.skipped_lines = stats.skipped_lines + 1
            else
                stats.messages = stats.messages + 1
                local msg = obj.message
                local ts = ts_of(obj)
                local role = msg.role
                if role == "user" then
                    if type(msg.content) == "table" then
                        local texts = {}
                        for _, block in ipairs(msg.content) do
                            if
                                type(block) == "table" and (block.type == "toolResult" or block.type == "tool_result")
                            then
                                push_tool_result(block, ts)
                            elseif type(block) == "table" and block.type == "text" and type(block.text) == "string" then
                                texts[#texts + 1] = block.text
                            elseif type(block) == "string" then
                                texts[#texts + 1] = block
                            elseif type(block) == "table" then
                                note_skipped_block(block.type)
                            else
                                note_skipped_block("non-table")
                            end
                        end
                        if #texts > 0 then
                            push("add_user_message", table.concat(texts, "\n"), ts, 0)
                            stats.user_messages = stats.user_messages + 1
                        end
                    elseif type(msg.content) == "string" then
                        push("add_user_message", msg.content, ts, 0)
                        stats.user_messages = stats.user_messages + 1
                    else
                        note_skipped_block("content:" .. type(msg.content))
                    end
                elseif role == "assistant" then
                    stats.assistant_messages = stats.assistant_messages + 1
                    push("on_agent_start", ts)
                    local content = msg.content
                    if type(content) == "string" then
                        stats.text_blocks = stats.text_blocks + 1
                        push("on_text_delta", content)
                    elseif type(content) == "table" then
                        for _, block in ipairs(content) do
                            if type(block) == "table" then
                                local bt = block.type
                                if bt == "thinking" or bt == "reasoning" then
                                    stats.thinking = stats.thinking + 1
                                    local text = type(block.thinking) == "string" and block.thinking or ""
                                    if text == "" and type(block.text) == "string" then
                                        text = block.text
                                    end
                                    push("on_thinking_start", {
                                        replay = true,
                                        unmeasured = true,
                                        started_at = ts,
                                        ended_at = ts,
                                    })
                                    if text ~= "" then
                                        push("on_thinking_delta", text)
                                    end
                                    push("on_thinking_end")
                                elseif bt == "text" then
                                    stats.text_blocks = stats.text_blocks + 1
                                    push("on_text_delta", type(block.text) == "string" and block.text or "")
                                elseif bt == "toolCall" or bt == "tool_call" or bt == "toolUse" then
                                    stats.tool_calls = stats.tool_calls + 1
                                    local id = block.id or ("call-" .. stats.tool_calls)
                                    local name = block.name or block.toolName or "unknown"
                                    local args = block.arguments or block.input or {}
                                    if type(args) == "string" then
                                        local aok, decoded = pcall(vim.json.decode, args)
                                        args = aok and type(decoded) == "table" and decoded or {}
                                    elseif type(args) ~= "table" then
                                        args = {}
                                    end
                                    pending[id] = { name = name, started_at = ts }
                                    push("on_tool_start", name, id, args, { replay = true, started_at = ts })
                                elseif bt == "toolResult" or bt == "tool_result" then
                                    push_tool_result(block, ts)
                                else
                                    note_skipped_block(bt)
                                end
                            else
                                note_skipped_block("non-table")
                            end
                        end
                    else
                        note_skipped_block("content:" .. type(content))
                    end
                    push("on_agent_end", "Completed", { seal_run = false })
                elseif role == "toolResult" or role == "tool_result" or role == "tool" then
                    push_tool_result({
                        toolCallId = msg.toolCallId or msg.tool_call_id or msg.id,
                        toolName = msg.toolName or msg.tool_name,
                        content = msg.content,
                        isError = msg.isError == true,
                        durationMs = type(msg.durationMs) == "number" and msg.durationMs or nil,
                    }, ts)
                else
                    note_skipped_entry("role:" .. tostring(role))
                end
            end
        end
    end
    f:close()
    if stats.messages > 0 then
        push("on_agent_end", "Completed")
    end
    return events, stats
end

-- Measurement runners --------------------------------------------------------

local function replay_sample(events, mode, phase)
    local do_count = phase == "count"
    local ctx = new_context(mode)
    local ms = 0
    local counts
    local saved_flush_ms = History._stream_flush_ms
    History._stream_flush_ms = 60000
    if do_count then
        with_sync_schedule(function(drain)
            counts = count_window(function()
                drive_events(ctx.h, events, drain)
            end)
        end)
    else
        with_sync_schedule(function(drain)
            ms = timed_window(function()
                drive_events(ctx.h, events, drain)
            end)
        end)
    end
    History._stream_flush_ms = saved_flush_ms
    local sample = snapshot_metrics(ctx, ms, counts)
    close_context(ctx)
    return sample
end

local function stream_sample(variant, spec, k, phase)
    local do_count = phase == "count"
    local mode = variant == "classic" and "classic" or "grouped"
    local ctx = new_context(mode)
    local h = ctx.h
    local setup_events = build_stream_setup(spec)
    with_sync_schedule(function(drain)
        drive_events(h, setup_events, drain)
    end)
    if variant == "grouped-expanded" then
        local run = h._runs and h._runs[1]
        if not run then
            close_context(ctx)
            error("stream: grouped fixture produced no run to expand")
        end
        h:_run_set_expanded(run, true)
    end

    local saved_flush_ms = History._stream_flush_ms
    History._stream_flush_ms = 60000
    local function ingest(drain)
        for i = 1, k do
            h:on_tool_update("bash", "live-1", {
                partialResult = {
                    content = {
                        {
                            type = "text",
                            text = string.format(
                                "live %02d line 1\nlive %02d line 2\nlive %02d line 3\nlive %02d line 4",
                                i,
                                i,
                                i,
                                i
                            ),
                        },
                    },
                },
            })
            h:on_thinking_delta(string.format("thinking chunk %02d; expiry check pending. ", i))
            h:_flush_stream()
            drain()
        end
    end
    local ms = 0
    local counts
    if do_count then
        with_sync_schedule(function(drain)
            counts = count_window(function()
                ingest(drain)
            end)
        end)
    else
        with_sync_schedule(function(drain)
            ms = timed_window(function()
                ingest(drain)
            end)
        end)
    end
    History._stream_flush_ms = saved_flush_ms
    local sample = snapshot_metrics(ctx, ms, counts)
    if do_count then
        sample.hidden_clean = variant ~= "grouped-hidden" or (counts.set_lines == 0 and counts.set_text == 0)
    end
    close_context(ctx)
    return sample
end

-- Report helpers -------------------------------------------------------------

local function rounded_ms(ms)
    return math.floor(ms * 1000 + 0.5) / 1000
end

local function rounded_ratio(r)
    if r == nil then
        return nil
    end
    return math.floor(r * 1000 + 0.5) / 1000
end

local function print_table(title, rows)
    log("")
    log(title)
    log(
        string.format(
            "%-30s %-16s %10s %8s %8s %6s %6s %6s %6s %6s %6s %6s %5s %6s",
            "case",
            "impl",
            "ms",
            "ratio",
            "vsHid",
            "lines",
            "ems",
            "setL",
            "setT",
            "getL",
            "setE",
            "getE",
            "diff",
            "lineC"
        )
    )
    for _, row in ipairs(rows) do
        local c = row.counts
        log(
            string.format(
                "%-30s %-16s %10.3f %8s %8s %6d %6d %6d %6d %6d %6d %6d %5d %6d",
                row.case,
                row.impl,
                row.ms,
                row.ratio and string.format("%.2fx", row.ratio) or "-",
                row.ratio_to_hidden and string.format("%.2fx", row.ratio_to_hidden) or "-",
                row.buf_lines,
                row.extmarks,
                c.set_lines,
                c.set_text,
                c.get_lines,
                c.set_extmark,
                c.get_extmarks,
                c.diff,
                c.line_count
            )
        )
    end
end

local function row_json(row)
    local out = {
        case = row.case,
        fixture = row.fixture,
        impl = row.impl,
        ms = rounded_ms(row.ms),
        ratio = rounded_ratio(row.ratio),
        buf_lines = row.buf_lines,
        extmarks = row.extmarks,
        counts = row.counts,
    }
    if row.ratio_to_hidden then
        out.ratio_to_hidden = rounded_ratio(row.ratio_to_hidden)
    end
    if row.hidden_clean ~= nil then
        out.hidden_clean = row.hidden_clean
    end
    return out
end

local function loglog_slope(xs, ys)
    local n = #xs
    if n < 2 then
        return nil
    end
    local sx, sy = 0, 0
    for i = 1, n do
        sx = sx + math.log(xs[i])
        sy = sy + math.log(ys[i])
    end
    local mx, my = sx / n, sy / n
    local num, den = 0, 0
    for i = 1, n do
        local dx = math.log(xs[i]) - mx
        local dy = math.log(ys[i]) - my
        num = num + dx * dy
        den = den + dx * dx
    end
    if den == 0 then
        return nil
    end
    return num / den
end

-- Main -----------------------------------------------------------------------

local function main()
    local fixtures_quick = opts.quick

    -- A. Replay fixture list.
    local replay_fixtures = {}
    do
        local events, meta = build_canonical({
            output_lines = fixtures_quick and 8 or 10,
            thinking_chars = fixtures_quick and 48 or 96,
            failures = 1,
            edits = 1,
        })
        replay_fixtures[#replay_fixtures + 1] = { events = events, meta = meta }
    end
    do
        local steps = fixtures_quick and 10 or 20
        local events, meta = build_single_run({
            steps = steps,
            output_lines = 30,
            thinking_chars = fixtures_quick and 48 or 96,
            fail_every = 10,
        })
        replay_fixtures[#replay_fixtures + 1] = { events = events, meta = meta }
    end
    do
        local events, meta = build_multi_turn({
            turns = fixtures_quick and 2 or 3,
            steps_per_turn = fixtures_quick and 3 or 6,
            output_lines = fixtures_quick and 10 or 20,
            thinking_chars = fixtures_quick and 48 or 64,
            fail_every = 4,
        })
        replay_fixtures[#replay_fixtures + 1] = { events = events, meta = meta }
    end

    -- B. Linear scaling steps.
    local linear_steps = fixtures_quick and { 5, 10, 20 } or { 10, 20, 40, 80 }
    local linear_fixtures = {}
    for _, n in ipairs(linear_steps) do
        local events, meta = build_single_run({
            steps = n,
            output_lines = 30,
            thinking_chars = 96,
            fail_every = 10,
        })
        linear_fixtures[#linear_fixtures + 1] = { events = events, meta = meta, n = n }
    end

    -- C. Toggle fixture.
    local toggle_events, toggle_meta = build_single_run({
        steps = fixtures_quick and 20 or 40,
        output_lines = 30,
        thinking_chars = 96,
        fail_every = 10,
        name = "toggle-run",
    })

    -- D. Stream fixture.
    local stream_k = fixtures_quick and 10 or 20
    local stream_spec = {
        prefix_steps = fixtures_quick and 3 or 5,
        output_lines = 30,
        thinking_chars = 64,
    }

    local headers = {
        model = machine_model(),
        load = load_average(),
        nvim = string.format("NVIM v%d.%d.%d", vim.version().major, vim.version().minor, vim.version().patch),
        root = root,
        impl = impl,
        module = history_source,
        runs = RUNS,
        quick = opts.quick,
        drain = "replay: queued vim.schedule drained per event (timer parked); stream: per-pair _flush_stream + drain",
        session = opts.session or "none (did not read ~/.pi)",
    }

    if not opts.json then
        log("bench: grouped assistant history render")
        log("model:    " .. headers.model)
        log("load:     " .. headers.load)
        log("nvim:     " .. headers.nvim)
        log("root:     " .. headers.root)
        log("impl:     " .. headers.impl .. " (lua/)")
        log("module:   " .. headers.module)
        log(string.format("runs:     %d timed round(s) per mode after warmup; quick=%s", RUNS, tostring(opts.quick)))
        log("drain:    " .. headers.drain)
        log("session:  " .. headers.session)
    end

    local result = {
        meta = headers,
        scenarios = {},
    }

    -- Scenario A: replay -----------------------------------------------------
    local replay_rows = {}
    for _, fixture in ipairs(replay_fixtures) do
        local medians = measure_modes({ "classic", "grouped" }, function(mode, phase)
            return replay_sample(fixture.events, mode, phase)
        end, RUNS)
        local classic = medians.classic
        local grouped = medians.grouped
        local ratio = classic.ms > 0 and (grouped.ms / classic.ms) or nil
        replay_rows[#replay_rows + 1] = {
            case = fixture.meta.name,
            fixture = fixture.meta.name,
            impl = "classic",
            ms = classic.ms,
            ratio = 1,
            counts = classic.counts,
            buf_lines = classic.buf_lines,
            extmarks = classic.extmarks,
        }
        replay_rows[#replay_rows + 1] = {
            case = fixture.meta.name,
            fixture = fixture.meta.name,
            impl = "grouped",
            ms = grouped.ms,
            ratio = ratio,
            counts = grouped.counts,
            buf_lines = grouped.buf_lines,
            extmarks = grouped.extmarks,
        }
    end
    result.scenarios.replay = { rows = replay_rows }
    if not opts.json then
        print_table("scenario A: replay (complete turn, event-by-event)", replay_rows)
    end

    -- Scenario B: linear scaling ---------------------------------------------
    local linear_rows = {}
    local linear_by_impl = { classic = {}, grouped = {} }
    for _, fixture in ipairs(linear_fixtures) do
        local medians = measure_modes({ "classic", "grouped" }, function(mode, phase)
            return replay_sample(fixture.events, mode, phase)
        end, RUNS)
        local classic = medians.classic
        local grouped = medians.grouped
        local ratio = classic.ms > 0 and (grouped.ms / classic.ms) or nil
        linear_by_impl.classic[#linear_by_impl.classic + 1] = { n = fixture.n, ms = classic.ms }
        linear_by_impl.grouped[#linear_by_impl.grouped + 1] = { n = fixture.n, ms = grouped.ms }
        local case = string.format("steps=%d", fixture.n)
        linear_rows[#linear_rows + 1] = {
            case = case,
            fixture = fixture.meta.name,
            impl = "classic",
            ms = classic.ms,
            ratio = 1,
            counts = classic.counts,
            buf_lines = classic.buf_lines,
            extmarks = classic.extmarks,
        }
        linear_rows[#linear_rows + 1] = {
            case = case,
            fixture = fixture.meta.name,
            impl = "grouped",
            ms = grouped.ms,
            ratio = ratio,
            counts = grouped.counts,
            buf_lines = grouped.buf_lines,
            extmarks = grouped.extmarks,
        }
    end

    local scaling = {}
    local scaling_warnings = {}
    for _, impl_name in ipairs({ "classic", "grouped" }) do
        local points = linear_by_impl[impl_name]
        local ns, ys, growth = {}, {}, {}
        for i = 1, #points do
            ns[i] = points[i].n
            ys[i] = points[i].ms
            if i > 1 then
                local grow = points[i - 1].ms > 0 and (points[i].ms / points[i - 1].ms) or nil
                local warn = grow ~= nil and grow > 2.4
                growth[#growth + 1] = {
                    from_n = points[i - 1].n,
                    to_n = points[i].n,
                    growth = grow,
                    warn = warn,
                }
                if warn then
                    scaling_warnings[#scaling_warnings + 1] = string.format(
                        "%s: %d -> %d is %.2fx (> 2.4x superlinear warning)",
                        impl_name,
                        points[i - 1].n,
                        points[i].n,
                        grow
                    )
                end
            end
        end
        local slope = loglog_slope(ns, ys)
        scaling[impl_name] = {
            growth = growth,
            loglog_slope = slope,
        }
    end
    result.scenarios.linear = {
        rows = linear_rows,
        scaling = scaling,
        warnings = scaling_warnings,
    }
    if not opts.json then
        print_table("scenario B: linear scaling (single run, output=30 lines/block)", linear_rows)
        for _, impl_name in ipairs({ "classic", "grouped" }) do
            local info = scaling[impl_name]
            local parts = {}
            for _, g in ipairs(info.growth) do
                parts[#parts + 1] =
                    string.format("%d->%d %.2fx%s", g.from_n, g.to_n, g.growth or 0, g.warn and " WARN" or "")
            end
            log(
                string.format(
                    "  scaling %-8s: %s; log-log slope=%s",
                    impl_name,
                    #parts > 0 and table.concat(parts, ", ") or "n/a",
                    info.loglog_slope and string.format("%.2f", info.loglog_slope) or "n/a"
                )
            )
        end
        for _, warning in ipairs(scaling_warnings) do
            log("  WARN " .. warning)
        end
    end

    -- Scenario C: expand-all/collapse-all via set_blocks_expanded ------------
    local toggle_medians = {}
    local toggle_counted = {}
    for _, mode in ipairs({ "classic", "grouped" }) do
        toggle_medians[mode] = { expand = {}, collapse = {} }
        toggle_counted[mode] = {}
    end
    local function run_toggle(mode, phase)
        local ctx = new_context(mode)
        with_sync_schedule(function(drain)
            drive_events(ctx.h, toggle_events, drain)
        end)
        local expand_sample, collapse_sample
        if phase == "count" then
            local expand_counts = count_window(function()
                ctx.h:set_blocks_expanded(true)
            end)
            expand_sample = snapshot_metrics(ctx, 0, expand_counts)
            local collapse_counts = count_window(function()
                ctx.h:set_blocks_expanded(false)
            end)
            collapse_sample = snapshot_metrics(ctx, 0, collapse_counts)
        else
            local expand_ms = timed_window(function()
                ctx.h:set_blocks_expanded(true)
            end)
            expand_sample = snapshot_metrics(ctx, expand_ms, nil)
            local collapse_ms = timed_window(function()
                ctx.h:set_blocks_expanded(false)
            end)
            collapse_sample = snapshot_metrics(ctx, collapse_ms, nil)
        end
        close_context(ctx)
        return expand_sample, collapse_sample
    end
    -- One untimed instrumented pass per mode, then warmup both modes.
    for _, mode in ipairs({ "classic", "grouped" }) do
        local expand_sample, collapse_sample = run_toggle(mode, "count")
        toggle_counted[mode].expand = expand_sample
        toggle_counted[mode].collapse = collapse_sample
    end
    for _, mode in ipairs({ "classic", "grouped" }) do
        run_toggle(mode, "warmup")
    end
    for round = 1, RUNS do
        local order = round % 2 == 0 and { "grouped", "classic" } or { "classic", "grouped" }
        for _, mode in ipairs(order) do
            local expand_sample, collapse_sample = run_toggle(mode, "timed")
            toggle_medians[mode].expand[#toggle_medians[mode].expand + 1] = expand_sample
            toggle_medians[mode].collapse[#toggle_medians[mode].collapse + 1] = collapse_sample
        end
    end
    local toggle_rows = {}
    for _, op in ipairs({ "expand", "collapse" }) do
        local classic = combine_counted(median_sample(toggle_medians.classic[op]), toggle_counted.classic[op])
        local grouped = combine_counted(median_sample(toggle_medians.grouped[op]), toggle_counted.grouped[op])
        local ratio = classic.ms > 0 and (grouped.ms / classic.ms) or nil
        local case = string.format("%s (%s)", op, toggle_meta.name)
        toggle_rows[#toggle_rows + 1] = {
            case = case,
            fixture = toggle_meta.name,
            impl = "classic",
            ms = classic.ms,
            ratio = 1,
            counts = classic.counts,
            buf_lines = classic.buf_lines,
            extmarks = classic.extmarks,
        }
        toggle_rows[#toggle_rows + 1] = {
            case = case,
            fixture = toggle_meta.name,
            impl = "grouped",
            ms = grouped.ms,
            ratio = ratio,
            counts = grouped.counts,
            buf_lines = grouped.buf_lines,
            extmarks = grouped.extmarks,
        }
    end
    result.scenarios.toggle = { rows = toggle_rows }
    if not opts.json then
        print_table("scenario C: expand-all/collapse-all via set_blocks_expanded(true/false)", toggle_rows)
    end

    -- Scenario D: stream hidden vs expanded ----------------------------------
    local stream_variants = { "classic", "grouped-hidden", "grouped-expanded" }
    local stream_medians = measure_modes(stream_variants, function(variant, phase)
        return stream_sample(variant, stream_spec, stream_k, phase)
    end, RUNS)
    local stream_classic_ms = stream_medians.classic.ms
    local stream_hidden_ms = stream_medians["grouped-hidden"].ms
    local stream_rows = {}
    local hidden_writes = {
        set_lines = stream_medians["grouped-hidden"].counts.set_lines,
        set_text = stream_medians["grouped-hidden"].counts.set_text,
        verified = stream_medians["grouped-hidden"].hidden_clean == true,
    }
    for _, variant in ipairs(stream_variants) do
        local sample = stream_medians[variant]
        local ratio = stream_classic_ms > 0 and (sample.ms / stream_classic_ms) or nil
        local ratio_hidden = nil
        if variant == "grouped-expanded" then
            ratio_hidden = stream_hidden_ms > 0 and (sample.ms / stream_hidden_ms) or nil
        end
        stream_rows[#stream_rows + 1] = {
            case = string.format("stream-k=%d", stream_k),
            fixture = string.format("stream-prefix-%d", stream_spec.prefix_steps),
            impl = variant,
            ms = sample.ms,
            ratio = ratio,
            ratio_to_hidden = ratio_hidden,
            counts = sample.counts,
            buf_lines = sample.buf_lines,
            extmarks = sample.extmarks,
            hidden_clean = variant == "grouped-hidden" and sample.hidden_clean or nil,
        }
    end
    result.scenarios.stream = {
        rows = stream_rows,
        hidden_writes = hidden_writes,
    }
    if not opts.json then
        print_table(
            string.format("scenario D: stream %d tool_update + thinking_delta pairs (ratio vs classic)", stream_k),
            stream_rows
        )
        log(
            string.format(
                "  hidden buffer writes: set_lines=%d set_text=%d (%s)",
                hidden_writes.set_lines,
                hidden_writes.set_text,
                hidden_writes.verified and "verified no buffer writes" or "WARN hidden run wrote the buffer"
            )
        )
        log(
            "  caveat: stream flushes once per event pair via _flush_stream(), overestimating the real "
                .. "30ms-coalesced absolute cost; use ratios only"
        )
    end

    -- Optional real session replay ------------------------------------------
    if opts.session then
        local session_events, session_stats = load_session(opts.session)
        local session_name = vim.fn.fnamemodify(opts.session, ":t")
        local session_medians = measure_modes({ "classic", "grouped" }, function(mode, phase)
            return replay_sample(session_events, mode, phase)
        end, 1)
        local classic = session_medians.classic
        local grouped = session_medians.grouped
        local ratio = classic.ms > 0 and (grouped.ms / classic.ms) or nil
        local session_rows = {
            {
                case = session_name,
                fixture = session_name,
                impl = "classic",
                ms = classic.ms,
                ratio = 1,
                counts = classic.counts,
                buf_lines = classic.buf_lines,
                extmarks = classic.extmarks,
            },
            {
                case = session_name,
                fixture = session_name,
                impl = "grouped",
                ms = grouped.ms,
                ratio = ratio,
                counts = grouped.counts,
                buf_lines = grouped.buf_lines,
                extmarks = grouped.extmarks,
            },
        }
        result.scenarios.session = {
            rows = session_rows,
            stats = session_stats,
        }
        if not opts.json then
            log("")
            log("session replay: " .. opts.session)
            log(
                string.format(
                    "  parsed: lines=%d messages=%d (user=%d assistant=%d) tool_calls=%d tool_results=%d thinking=%d text=%d",
                    session_stats.lines,
                    session_stats.messages,
                    session_stats.user_messages,
                    session_stats.assistant_messages,
                    session_stats.tool_calls,
                    session_stats.tool_results,
                    session_stats.thinking,
                    session_stats.text_blocks
                )
            )
            log(
                string.format(
                    "  skipped: entries=%d parse_errors=%d skipped_lines=%d skipped_blocks=%d",
                    session_stats.skipped_entries,
                    session_stats.parse_errors,
                    session_stats.skipped_lines,
                    session_stats.skipped_blocks
                )
            )
            if next(session_stats.skipped_entry_types) then
                log("  skipped entry types: " .. map_list(session_stats.skipped_entry_types))
            end
            if next(session_stats.skipped_block_types) then
                log("  skipped block types: " .. map_list(session_stats.skipped_block_types))
            end
            if session_stats.parse_errors > 0 or session_stats.skipped_entries > 0 then
                log("  WARN: session contained skipped/unknown entries; counts above are explicit, not silent")
            end
            print_table("session replay (" .. session_name .. ")", session_rows)
        end
    end

    -- JSON output ------------------------------------------------------------
    local payload = {
        meta = result.meta,
        scenarios = {},
    }
    for name, scenario in pairs(result.scenarios) do
        local out = {}
        if scenario.rows then
            local rows = {}
            for _, row in ipairs(scenario.rows) do
                rows[#rows + 1] = row_json(row)
            end
            out.rows = rows
        end
        if scenario.scaling then
            local scaling_out = {}
            for impl_name, info in pairs(scenario.scaling) do
                local growth = {}
                for _, g in ipairs(info.growth) do
                    growth[#growth + 1] = {
                        from_n = g.from_n,
                        to_n = g.to_n,
                        growth = rounded_ratio(g.growth),
                        warn = g.warn,
                    }
                end
                scaling_out[impl_name] = {
                    growth = growth,
                    loglog_slope = info.loglog_slope and math.floor(info.loglog_slope * 1000 + 0.5) / 1000 or nil,
                }
            end
            out.scaling = scaling_out
            out.warnings = scenario.warnings
        end
        if scenario.hidden_writes then
            out.hidden_writes = scenario.hidden_writes
        end
        if scenario.stats then
            out.stats = scenario.stats
        end
        payload.scenarios[name] = out
    end
    local encoded = vim.json.encode(payload)
    io.stdout:write(encoded, "\n")
    vim.cmd("cq 0")
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
    io.stderr:write("grouped_render: " .. tostring(err) .. "\n")
    vim.cmd("cq 1")
end
