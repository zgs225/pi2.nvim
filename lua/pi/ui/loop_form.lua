--- Loop Builder: the single-screen form float for `/loop` with no arguments.
---
--- The form owns presentation and interaction only. Every value it collects is
--- validated through `require("pi.loop").validate_start_opts` while it is being
--- edited, so an invalid combination is visible before `s` is pressed, and the
--- loop itself is created only through `require("pi.loop").start` — the form
--- never starts a loop any other way, which keeps the RPC/notification side of
--- a start in one place.
---
--- Keys are buffer-local normal-mode maps on purpose, same contract as the ask
--- float (lua/pi/ui/ask.lua): the buffer is read-only, and a delayed
--- `startinsert` aimed at the chat prompt would otherwise land here and turn
--- every key into an E21. `q`/`<Esc>` cancel without side effects and hand
--- insert mode back to whoever had it; a field's edit/select dialog opens on
--- top of the form, so the form must not close itself on `BufLeave`.

local Ft = require("pi.filetypes")
local Highlights = require("pi.ui.highlights")

local M = {}

local ns = vim.api.nvim_create_namespace("pi-loop-form")

--- Values the form collects, keyed by field key. Always strings: the form is a
--- text form, and the conversion to the typed `start` options happens in
--- `build_opts`.
---@alias pi.LoopFormValues table<string, string>

---@class pi.LoopFormField
---@field key string Field key in `pi.LoopFormValues` (and in the row order)
---@field label string Column label
---@field kind "choice"|"text" Choice fields open the select dialog, text fields the input dialog
---@field hint string Constraint/example line shown while this field is selected
---@field multiline? boolean Open the input dialog in multiline mode

---@class pi.LoopFormState
---@field tab integer Owning tabpage (one form per tab)
---@field buf integer Form buffer
---@field win integer Form float window
---@field session pi.Session Session the loop is started in
---@field on_started fun(loop: any)|nil Called after a successful start
---@field origin_win integer|nil Window that had focus when the form opened; close returns focus here
---@field was_insert boolean The editor was in insert mode when the form opened
---@field field string Key of the selected row (`"start"` for the action row)
---@field values pi.LoopFormValues
---@field start_error string|nil Error of the last `start` attempt (not a validation error)
---@field closing boolean Cleanup already ran (also set by `_reset`)
---@field width integer|nil Grow-only measured float width while the form is open
---@field resize_group integer|nil `VimResized` augroup id for this form

--- Label column width: wide enough for `Until marker:` plus a space.
local LABEL_WIDTH = 18

--- Narrowest form that still shows `duration like 30s, 5m, 1.5h, 1d (min 1m)`.
local MIN_WIDTH = 46

---@type table<integer, pi.LoopFormState>
local active = {}

---@type { label: string, value: string }[]
local SCHEDULE_CHOICES = {
    { label = "interval — repeat every duration", value = "interval" },
    { label = "cron — five-field cron expression", value = "cron" },
    { label = "at — daily HH:MM", value = "at" },
}

---@type { label: string, value: string }[]
local PACE_FIXED = { { label = "fixed — same delay every round", value = "fixed" } }
local PACE_ALL = {
    { label = "fixed — same delay every round", value = "fixed" },
    { label = "auto — self-paced by the agent (interval only)", value = "auto" },
}

---@type { label: string, value: string }[]
local CONTEXT_CHOICES = {
    { label = "reuse — run in this conversation", value = "reuse" },
    { label = "fresh — clean child session per round", value = "fresh" },
}

--- Row order of the form. Visibility is dynamic: the schedule choice decides
--- whether interval, cron or at is on screen, and `tz` belongs to cron/at.
---@type pi.LoopFormField[]
local FIELDS = {
    {
        key = "schedule",
        label = "Schedule",
        kind = "choice",
        hint = "interval · cron (5 fields) · at (daily HH:MM)",
    },
    { key = "interval", label = "Interval", kind = "text", hint = "duration like 30s, 5m, 1.5h, 1d (min 1m)" },
    {
        key = "cron",
        label = "Cron",
        kind = "text",
        hint = "five fields: min hour day month weekday, e.g. */15 * * * *",
    },
    { key = "at", label = "At", kind = "text", hint = "daily HH:MM in 24h form, e.g. 09:30" },
    {
        key = "tz",
        label = "Time zone",
        kind = "text",
        hint = "IANA zone, e.g. Asia/Shanghai (empty: local/config)",
    },
    {
        key = "pace",
        label = "Pace",
        kind = "choice",
        hint = "fixed: same delay · auto: self-paced (interval only)",
    },
    {
        key = "context",
        label = "Context",
        kind = "choice",
        hint = "reuse: this conversation · fresh: clean child per round",
    },
    { key = "max", label = "Max rounds", kind = "text", hint = "positive integer; empty = no limit" },
    { key = "for", label = "Expires in", kind = "text", hint = "duration like 12h, 1d (at most 30d); empty = 30d" },
    {
        key = "until_marker",
        label = "Until marker",
        kind = "text",
        hint = "single token matched in the output, e.g. DONE",
    },
    {
        key = "prompt",
        label = "Prompt",
        kind = "text",
        hint = "empty: loop.md when present, else the builtin loop prompt",
        multiline = true,
    },
}

---@type table<string, pi.LoopFormField>
local FIELDS_BY_KEY = {}
for _, field in ipairs(FIELDS) do
    FIELDS_BY_KEY[field.key] = field
end

local KEY_HINT = "j/k move · <CR> edit/select · s start · q cancel"
local START_LABEL = "Start loop"
local START_HINT = "start the loop with the values above"

--- Strip control characters (newlines included) so a multi-line prompt or a
--- multi-line error message cannot break the single-row layout.
---@param text any
---@return string
local function sanitize(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (text:gsub("%c", " "))
end

--- Truncate `text` to at most `max_width` display columns (UTF-8 safe).
---@param text string
---@param max_width integer
---@return string
local function truncate(text, max_width)
    if vim.fn.strdisplaywidth(text) <= max_width then
        return text
    end
    if max_width <= 1 then
        return "…"
    end
    local out, used = "", 0
    for _, char in ipairs(vim.fn.split(text, "\\zs")) do
        local width = vim.fn.strdisplaywidth(char)
        if used + width > max_width - 1 then
            break
        end
        out = out .. char
        used = used + width
    end
    return out .. "…"
end

--- Right-pad `text` to `width` display columns.
---@param text string
---@param width integer
---@return string
local function pad(text, width)
    local used = vim.fn.strdisplaywidth(text)
    if used >= width then
        return text
    end
    return text .. string.rep(" ", width - used)
end

--- Default and floor of `loop.default_interval_ms`, mirroring the engine
--- (`lua/pi/loop.lua`): an omitted value is 10 minutes, anything valid below
--- one minute is one minute.
local DEFAULT_INTERVAL_MS = 600000
local MIN_INTERVAL_MS = 60000

--- Interval in milliseconds in the engine's duration syntax — the units
--- `parse_duration_token` accepts (`30s`, `5m`, `1.5h`, `90.001s`, `1d`). A
--- sub-second remainder is printed as decimal seconds, never as `ms`: the
--- duration grammar has no millisecond unit, so `90001ms` would prefill a value
--- the form itself rejects on open.
---@param ms number
---@return string
local function format_duration(ms)
    if type(ms) ~= "number" or ms <= 0 then
        return tostring(ms)
    end
    ms = math.floor(ms)
    if ms % 86400000 == 0 then
        return string.format("%dd", ms / 86400000)
    end
    if ms % 3600000 == 0 then
        return string.format("%dh", ms / 3600000)
    end
    if ms % 60000 == 0 then
        return string.format("%dm", ms / 60000)
    end
    if ms % 1000 == 0 then
        return string.format("%ds", ms / 1000)
    end
    -- `%.3f` is exact for an integer millisecond count (no scientific notation,
    -- no lost digits) and the trailing zeros of `90.100` are noise in a form.
    local seconds = string.format("%.3f", ms / 1000):gsub("0+$", ""):gsub("%.$", "")
    return seconds .. "s"
end

--- `loop.default_interval_ms`, read at call time (never cached: the form may be
--- opened long after `pi.setup()`), with the engine's own rules: a valid value
--- below one minute clamps to one minute, an invalid one falls back to the
--- 10-minute default. Prefilling anything else would open the form with an error
--- the reader did not cause.
---@return integer
local function default_interval_ms()
    local loop = require("pi.config").options.loop or {}
    local value = loop.default_interval_ms
    if type(value) ~= "number" or value ~= value or value <= 0 or value == math.huge then
        return DEFAULT_INTERVAL_MS
    end
    local ms = math.floor(value)
    if ms < MIN_INTERVAL_MS then
        return MIN_INTERVAL_MS
    end
    return ms
end

--- `loop.context`, normalized to the two values the backend accepts.
---@return "reuse"|"fresh"
local function default_context()
    local context = (require("pi.config").options.loop or {}).context
    if context == "fresh" or context == "reuse" then
        return context
    end
    return "reuse"
end

--- Placeholder shown for an empty value: it names the default the backend uses.
---@param key string
---@return string
local function placeholder(key)
    if key == "interval" then
        return "(default " .. format_duration(default_interval_ms()) .. ")"
    elseif key == "cron" or key == "at" then
        return "(required)"
    elseif key == "tz" then
        return "(local)"
    elseif key == "max" then
        return "(none)"
    elseif key == "for" then
        return "(30d default)"
    elseif key == "until_marker" then
        return "(none)"
    elseif key == "prompt" then
        return "(default: loop.md → builtin)"
    end
    return ""
end

--- What a field row shows: its sanitized value, or the placeholder that names
--- the backing default when it is empty.
---@param state pi.LoopFormState
---@param key string
---@return string
local function field_shown(state, key)
    local raw = state.values[key]
    return (type(raw) == "string" and vim.trim(raw) ~= "") and sanitize(raw) or placeholder(key)
end

--- Shared float geometry (`dialog.border` / max width / max height).
---@return { border: any, editor_w: integer, editor_h: integer, cap_w: integer, cap_h: integer }
local function geometry()
    local dialog = require("pi.config").options.dialog or {}
    local border = dialog.border or "rounded"
    local max_width = type(dialog.max_width) == "number" and dialog.max_width or 0.8
    local max_height = type(dialog.max_height) == "number" and dialog.max_height or 0.8
    local editor_w = vim.o.columns
    local editor_h = vim.o.lines - vim.o.cmdheight
    local cap_w = max_width < 1 and math.floor(editor_w * max_width) or math.floor(max_width)
    local cap_h = max_height < 1 and math.floor(editor_h * max_height) or math.floor(max_height)
    return {
        border = border,
        editor_w = editor_w,
        editor_h = editor_h,
        cap_w = math.max(20, cap_w),
        cap_h = math.max(6, cap_h),
    }
end

--- @param state pi.LoopFormState
--- @param field pi.LoopFormField
--- @return boolean
local function field_visible(state, field)
    local schedule = state.values.schedule
    if field.key == "interval" then
        return schedule == "interval"
    elseif field.key == "cron" then
        return schedule == "cron"
    elseif field.key == "at" then
        return schedule == "at"
    elseif field.key == "tz" then
        return schedule ~= "interval"
    end
    return true
end

--- Rows `j`/`k` move between: the visible fields in order, then `Start loop`.
---@param state pi.LoopFormState
---@return string[]
local function selectable_keys(state)
    local keys = {}
    for _, field in ipairs(FIELDS) do
        if field_visible(state, field) then
            keys[#keys + 1] = field.key
        end
    end
    keys[#keys + 1] = "start"
    return keys
end

--- Keep the selection on a visible row after the schedule changed the layout.
---@param state pi.LoopFormState
local function normalize_field(state)
    local keys = selectable_keys(state)
    for _, key in ipairs(keys) do
        if key == state.field then
            return
        end
    end
    state.field = keys[1]
end

--- The `start` options the form describes. Built fresh on every render, so an
--- edit is validated against exactly what a submission would send.
---@param state pi.LoopFormState
---@return table opts
---@return string|nil err Form-level error (the backend never sees this)
local function build_opts(state)
    local values = state.values
    local opts = {}
    if values.schedule == "interval" then
        if vim.trim(values.interval) ~= "" then
            opts.interval = values.interval
        end
    elseif values.schedule == "cron" then
        -- Empty on purpose: validate_start_opts owns the "cron is required" error.
        opts.cron = values.cron
    else
        opts.at = values.at
    end
    if values.schedule ~= "interval" and vim.trim(values.tz) ~= "" then
        opts.tz = values.tz
    end
    opts.pace = values.pace
    opts.context = values.context
    local max = vim.trim(values.max)
    if max ~= "" then
        if max:match("^%d+$") then
            opts.max_iterations = tonumber(max)
        else
            -- Not a number: hand the raw text over so the backend reports it.
            opts.max_iterations = values.max
        end
    end
    if vim.trim(values["for"]) ~= "" then
        opts.duration = values["for"]
    end
    local until_marker = vim.trim(values.until_marker)
    if until_marker ~= "" then
        if until_marker:match("%s") then
            return opts, "until must be a single token without whitespace"
        end
        opts.until_marker = until_marker
    end
    if vim.trim(values.prompt) ~= "" then
        -- The raw text survives: the backend trims and validates the prompt.
        opts.prompt = values.prompt
    end
    return opts, nil
end

--- @param state pi.LoopFormState
--- @return table opts
--- @return table|nil normalized
--- @return string|nil err
local function preview(state)
    local opts, form_err = build_opts(state)
    if form_err ~= nil then
        return opts, nil, form_err
    end
    local Loop = require("pi.loop")
    if type(Loop.validate_start_opts) ~= "function" then
        return opts, nil, "loop validation unavailable"
    end
    local ok, normalized, err = pcall(Loop.validate_start_opts, opts)
    if not ok then
        return opts, nil, tostring(normalized)
    end
    if normalized == nil then
        return opts, nil, type(err) == "string" and err or "invalid options"
    end
    return opts, normalized, nil
end

--- What will start, from the normalized options: the schedule on the first
--- line, everything the schedule does not already say on the second. Two lines
--- keep the whole plan inside the float's width at 80 columns — a single line
--- lost max/expiry/until/prompt to truncation exactly where it matters.
---@param state pi.LoopFormState
---@param normalized table
---@return string[]
local function summary_lines(state, normalized)
    local schedule
    if state.values.schedule == "at" then
        schedule = "at " .. sanitize(state.values.at)
    elseif state.values.schedule == "cron" then
        schedule = "cron " .. sanitize(state.values.cron)
    else
        schedule = "every " .. format_duration(normalized.interval_ms or default_interval_ms())
    end
    if state.values.schedule ~= "interval" and vim.trim(state.values.tz) ~= "" then
        schedule = schedule .. " tz " .. sanitize(vim.trim(state.values.tz))
    end
    local schedule_parts = {
        schedule,
        "pace " .. sanitize(normalized.pace or "fixed"),
        "context " .. sanitize(normalized.context or default_context()),
    }
    local policy_parts = {
        "max " .. (normalized.max_iterations and tostring(normalized.max_iterations) or "none"),
    }
    if type(normalized.expires_in_ms) == "number" then
        policy_parts[#policy_parts + 1] = "expires " .. format_duration(normalized.expires_in_ms)
    end
    policy_parts[#policy_parts + 1] = "until "
        .. (normalized.until_marker and sanitize(normalized.until_marker) or "none")
    policy_parts[#policy_parts + 1] = "prompt " .. (normalized.prompt and "custom" or "default")
    return { table.concat(schedule_parts, " · "), table.concat(policy_parts, " · ") }
end

--- The selected row's hint line and the remaining chrome rows (error, or
--- warnings + summary, then the key hint), in render order.
---@param state pi.LoopFormState
---@param normalized table|nil
---@param err string|nil
---@return string hint_text
---@return { text: string, group: string }[] chrome
local function chrome_items(state, normalized, err)
    local field = FIELDS_BY_KEY[state.field]
    local hint = state.field == "start" and START_HINT or (field and field.hint) or ""
    local hint_text = "  " .. sanitize(hint)
    local chrome = {} ---@type { text: string, group: string }[]
    if err ~= nil then
        chrome[#chrome + 1] = { text = "Error: " .. sanitize(err), group = "PiLoopFormError" }
    else
        local warnings = {}
        for _, warning in ipairs((normalized and normalized.warnings) or {}) do
            warnings[#warnings + 1] = sanitize(warning)
        end
        if #warnings > 0 then
            chrome[#chrome + 1] = { text = "Warning: " .. table.concat(warnings, " · "), group = "PiWarning" }
        end
        if normalized ~= nil then
            for _, line in ipairs(summary_lines(state, normalized)) do
                chrome[#chrome + 1] = { text = line, group = "PiLoopFormSummary" }
            end
        end
    end
    chrome[#chrome + 1] = { text = KEY_HINT, group = "PiLoopFormHint" }
    return hint_text, chrome
end

--- The selection-independent width basis: every field hint (including the
--- hidden schedule rows), the start hint, the chrome rows and the visible
--- values decide the width, so moving between rows with j/k can never resize
--- or re-center the float.
---@param state pi.LoopFormState
---@param geo { border: any, editor_w: integer, editor_h: integer, cap_w: integer, cap_h: integer }
---@param chrome { text: string, group: string }[]
---@return integer
local function measure_width(state, geo, chrome)
    local width = MIN_WIDTH
    -- j/k must never resize the float: every hint is measured even for
    -- invisible schedule rows.
    for _, field in ipairs(FIELDS) do
        local hint_width = 2 + vim.fn.strdisplaywidth(sanitize(field.hint))
        if hint_width > width then
            width = hint_width
        end
    end
    local start_hint_width = 2 + vim.fn.strdisplaywidth(START_HINT)
    if start_hint_width > width then
        width = start_hint_width
    end
    for _, item in ipairs(chrome) do
        local line_width = vim.fn.strdisplaywidth(item.text)
        if line_width > width then
            width = line_width
        end
    end
    for _, candidate in ipairs(FIELDS) do
        if field_visible(state, candidate) then
            local line_width = LABEL_WIDTH + vim.fn.strdisplaywidth(field_shown(state, candidate.key))
            if line_width > width then
                width = line_width
            end
        end
    end
    return math.max(20, math.min(width, geo.cap_w))
end

--- Redraw the form and keep the selection/cursor in sync with the state.
---@param state pi.LoopFormState
---@return nil
local function render(state)
    if state.closing then
        return
    end
    local buf, win = state.buf, state.win
    if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then
        return
    end

    normalize_field(state)

    local _, normalized, err = preview(state)
    if err == nil and state.start_error ~= nil then
        err = state.start_error
    end

    local geo = geometry()
    local hint_text, chrome = chrome_items(state, normalized, err)
    local width = math.max(state.width or 0, measure_width(state, geo, chrome))
    state.width = width
    local value_width = math.max(4, width - LABEL_WIDTH)

    local lines = {} ---@type string[]
    ---@type { row: integer, group: string, from: integer, to: integer }[]
    local segments = {}
    local selected_row = nil

    ---@param text string
    ---@param group string
    ---@param from integer
    ---@param to integer
    local function add(text, group, from, to)
        lines[#lines + 1] = text
        segments[#segments + 1] = { row = #lines - 1, group = group, from = from, to = to }
    end

    for _, candidate in ipairs(FIELDS) do
        if field_visible(state, candidate) then
            local shown = field_shown(state, candidate.key)
            local line = pad(candidate.label .. ":", LABEL_WIDTH) .. truncate(shown, value_width)
            local row = #lines
            add(line, "PiLoopFormLabel", 0, LABEL_WIDTH)
            segments[#segments + 1] = { row = row, group = "PiLoopFormValue", from = LABEL_WIDTH, to = #line }
            if state.field == candidate.key then
                selected_row = row
            end
        end
    end

    local start_row = #lines
    add(START_LABEL, "PiLoopFormValue", 0, #START_LABEL)
    if state.field == "start" then
        selected_row = start_row
    end

    local hint_line = truncate(hint_text, width)
    add(hint_line, "PiLoopFormHint", 0, #hint_line)

    for _, item in ipairs(chrome) do
        local text = truncate(item.text, width)
        add(text, item.group, 0, #text)
    end

    local same = true
    local current = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if #current ~= #lines then
        same = false
    else
        for index = 1, #lines do
            if current[index] ~= lines[index] then
                same = false
                break
            end
        end
    end
    if not same then
        vim.bo[buf].modifiable = true
        pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, lines)
        vim.bo[buf].modifiable = false
    end

    pcall(vim.api.nvim_buf_clear_namespace, buf, ns, 0, -1)
    for _, segment in ipairs(segments) do
        if segment.to > segment.from then
            pcall(vim.api.nvim_buf_add_highlight, buf, ns, segment.group, segment.row, segment.from, segment.to)
        end
    end
    if selected_row ~= nil then
        pcall(vim.api.nvim_buf_set_extmark, buf, ns, selected_row, 0, {
            line_hl_group = "PiLoopFormSelected",
            priority = 4096,
        })
    end

    local height = math.max(1, math.min(#lines, geo.cap_h - 2))
    local config = vim.api.nvim_win_get_config(win)
    config.width = width
    config.height = height
    config.row = math.max(0, math.floor((geo.editor_h - height) / 2))
    config.col = math.max(0, math.floor((geo.editor_w - width) / 2))
    pcall(vim.api.nvim_win_set_config, win, config)

    if selected_row ~= nil then
        pcall(vim.api.nvim_win_set_cursor, win, { selected_row + 1, 0 })
    end
end

--- Hand focus back to the window the form was opened from.
---
--- Neovim restores focus to the *form window's* "previous window", and opening a
--- field dialog rewrites that: the dialog takes focus, `focus_and_render` takes
--- it back for the form, so the remembered window becomes the dialog's
--- neighbour (the sessions split, say) instead of the prompt that triggered
--- `/loop`. The origin is therefore recorded at open and restored explicitly.
---@param state pi.LoopFormState
---@return integer|nil focused_window
local function restore_origin(state)
    local origin = state.origin_win
    if type(origin) ~= "number" then
        return nil
    end
    if origin == state.win or not vim.api.nvim_win_is_valid(origin) then
        return nil
    end
    if vim.api.nvim_win_get_tabpage(origin) ~= state.tab then
        return nil
    end
    if not pcall(vim.api.nvim_set_current_win, origin) then
        return nil
    end
    return origin
end

--- @param state pi.LoopFormState
--- @param restore_insert boolean
--- @return nil
local function close(state, restore_insert)
    if state.closing then
        return
    end
    state.closing = true
    if active[state.tab] == state then
        active[state.tab] = nil
    end
    if state.resize_group ~= nil then
        pcall(vim.api.nvim_del_augroup_by_id, state.resize_group)
        state.resize_group = nil
    end
    local buf, win = state.buf, state.win
    pcall(function()
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
        if vim.api.nvim_buf_is_valid(buf) then
            vim.api.nvim_buf_delete(buf, { force = true })
        end
    end)
    -- Focus first, insert mode second: `startinsert` acts on the current
    -- window's buffer, and nvim's own restore can point at a split.
    local origin = restore_origin(state)
    if restore_insert and state.was_insert then
        vim.schedule(function()
            -- The origin is gone (session ended, window closed): fall back to
            -- whatever the editor restored, and only insert where the buffer
            -- can take typed text — a read-only history buffer would just
            -- reject the startinsert.
            local target = origin
            if target == nil or not vim.api.nvim_win_is_valid(target) then
                target = vim.api.nvim_get_current_win()
            end
            if vim.api.nvim_get_current_win() ~= target then
                if not pcall(vim.api.nvim_set_current_win, target) then
                    return
                end
            end
            local target_buf = vim.api.nvim_win_get_buf(target)
            if vim.api.nvim_get_mode().mode:match("^n") and vim.bo[target_buf].modifiable then
                pcall(vim.cmd, "startinsert")
            end
        end)
    end
end

--- Focus the form again after a sub-dialog answered (possibly synchronously).
---@param state pi.LoopFormState
--- @return nil
local function focus_and_render(state)
    if state.closing then
        return
    end
    local win = state.win
    if not vim.api.nvim_win_is_valid(win) then
        close(state, true)
        return
    end
    if vim.api.nvim_get_current_win() ~= win then
        pcall(vim.api.nvim_set_current_win, win)
    end
    render(state)
end

--- @param state pi.LoopFormState
--- @param delta integer
--- @return nil
local function move(state, delta)
    local keys = selectable_keys(state)
    local index = 1
    for position, key in ipairs(keys) do
        if key == state.field then
            index = position
            break
        end
    end
    index = math.max(1, math.min(#keys, index + delta))
    if keys[index] ~= state.field then
        state.start_error = nil
    end
    state.field = keys[index]
    render(state)
end

--- Open the select/input dialog for one field and apply the answer.
---@param state pi.LoopFormState
---@param field pi.LoopFormField
---@return nil
local function edit_field(state, field)
    if field.kind == "choice" then
        local choices
        if field.key == "schedule" then
            choices = SCHEDULE_CHOICES
        elseif field.key == "pace" then
            choices = state.values.schedule == "interval" and PACE_ALL or PACE_FIXED
        else
            choices = CONTEXT_CHOICES
        end
        local labels, values = {}, {}
        for _, choice in ipairs(choices) do
            labels[#labels + 1] = choice.label
            values[choice.label] = choice.value
        end
        require("pi.ui.dialog").select({
            title = "Loop: " .. field.label,
            options = labels,
            kind = "pi-loop-form",
        }, function(choice)
            -- nil is "cancelled": keep the value, keep the form.
            if choice ~= nil then
                local value = values[choice] or choice
                state.values[field.key] = value
                state.start_error = nil
                -- cron/at schedules are never self-paced: the backend rejects
                -- pace=auto there, so the form settles the pace itself.
                if field.key == "schedule" and value ~= "interval" then
                    state.values.pace = "fixed"
                end
            end
            focus_and_render(state)
        end)
        return
    end
    require("pi.ui.dialog").input({
        title = "Loop: " .. field.label,
        default = state.values[field.key] or "",
        multiline = field.key == "prompt",
    }, function(value)
        if value ~= nil then
            state.values[field.key] = value
            state.start_error = nil
        end
        focus_and_render(state)
    end)
end

--- @param state pi.LoopFormState
--- @return nil
local function submit(state)
    local opts = build_opts(state)
    local _, normalized, err = preview(state)
    if err ~= nil or normalized == nil then
        state.start_error = nil
        render(state)
        return
    end
    state.start_error = nil
    local loop, start_err = require("pi.loop").start(state.session, opts)
    if loop == nil then
        state.start_error = start_err or "failed to start loop"
        render(state)
        return
    end
    local on_started = state.on_started
    close(state, true)
    if on_started ~= nil then
        on_started(loop)
    end
end

--- Open the Loop Builder form.
---
--- `opts.session` overrides the current tab's session (used by callers that
--- already hold one); `opts.on_started` runs after a successful start, with the
--- loop `pi.loop.start` returned. Returns `false, "no_session"` when there is
--- nothing to start a loop in, and `false, "busy"` when this tab already shows
--- a form (which is then focused instead of duplicated).
---@param opts? { session?: pi.Session, on_started?: fun(loop: any) }
---@return boolean opened
---@return string|nil reason
function M.open(opts)
    opts = opts or {}
    local tab = vim.api.nvim_get_current_tabpage()
    local existing = active[tab]
    if existing ~= nil then
        if not existing.closing and vim.api.nvim_win_is_valid(existing.win) then
            pcall(vim.api.nvim_set_current_win, existing.win)
            render(existing)
            return false, "busy"
        end
        active[tab] = nil
    end

    local session = opts.session
    if session == nil then
        session = require("pi.sessions.manager").get()
    end
    if session == nil then
        require("pi.notify").warn("No active session")
        return false, "no_session"
    end

    local geo = geometry()

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].buflisted = false
    vim.bo[buf].filetype = Ft.loop_form
    vim.bo[buf].completefunc = ""
    vim.bo[buf].omnifunc = ""
    vim.bo[buf].modifiable = false
    vim.bo[buf].undolevels = -1

    local height = math.max(1, math.min(12, geo.cap_h - 2))

    -- Insert mode belongs to the editor, not to the float: a deferred
    -- `startinsert` from the prompt would land on this read-only buffer.
    local was_insert = vim.fn.mode():match("^i") ~= nil
    -- The window the reader came from (`/loop`, `:PiLoop form`, the panel's
    -- `n`). Recorded before the float takes focus; `close` returns focus here
    -- because nvim's own restore is poisoned by any nested field dialog.
    ---@type integer|nil
    local origin_win = vim.api.nvim_get_current_win()
    if not vim.api.nvim_win_is_valid(origin_win) then
        origin_win = nil
    end
    vim.cmd("stopinsert")

    ---@type pi.LoopFormState
    local state = {
        tab = tab,
        buf = buf,
        win = 0,
        session = session,
        on_started = opts.on_started,
        origin_win = origin_win,
        was_insert = was_insert,
        field = "schedule",
        values = {
            schedule = "interval",
            interval = format_duration(default_interval_ms()),
            cron = "",
            at = "",
            tz = "",
            pace = "fixed",
            context = default_context(),
            max = "",
            ["for"] = "",
            ["until_marker"] = "",
            prompt = "",
        },
        start_error = nil,
        closing = false,
        width = nil,
        resize_group = nil,
    }

    -- Decide the width from the same basis `render` uses before the float is
    -- shown, so the first render cannot resize or re-center it.
    local _, normalized, err = preview(state)
    local _, chrome = chrome_items(state, normalized, err)
    local width = measure_width(state, geo, chrome)
    state.width = width

    local win = vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        row = math.max(0, math.floor((geo.editor_h - height) / 2)),
        col = math.max(0, math.floor((geo.editor_w - width) / 2)),
        width = width,
        height = height,
        style = "minimal",
        border = geo.border,
        title = " Loop Builder ",
        title_pos = "center",
    })
    state.win = win
    vim.wo[win].winhighlight = Highlights.LOOP_FORM_WINHIGHLIGHT
    vim.wo[win].signcolumn = "no"
    vim.wo[win].cursorline = false
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].list = false
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].spell = false

    active[tab] = state

    vim.api.nvim_create_autocmd("InsertEnter", {
        buffer = buf,
        callback = function()
            vim.cmd("stopinsert")
            vim.schedule(function()
                if vim.api.nvim_get_mode().mode:match("^i") then
                    vim.cmd("stopinsert")
                end
            end)
        end,
    })

    ---@param lhs string
    ---@param fn fun()
    ---@param desc string
    local function map(lhs, fn, desc)
        vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
    end

    map("j", function()
        move(state, 1)
    end, "Pi loop form: next field")
    map("k", function()
        move(state, -1)
    end, "Pi loop form: previous field")
    map("<CR>", function()
        if state.field == "start" then
            submit(state)
            return
        end
        local field = FIELDS_BY_KEY[state.field]
        if field ~= nil then
            edit_field(state, field)
        end
    end, "Pi loop form: edit field / start")
    map("s", function()
        submit(state)
    end, "Pi loop form: start loop")
    map("q", function()
        close(state, true)
    end, "Pi loop form: cancel")
    map("<Esc>", function()
        close(state, true)
    end, "Pi loop form: cancel")

    -- A scheduled focus change elsewhere can win the race against
    -- nvim_open_win; re-assert once the loop settles, and re-assert normal mode
    -- for a `startinsert` that was already in flight.
    vim.schedule(function()
        if state.closing or not vim.api.nvim_win_is_valid(win) then
            return
        end
        if vim.api.nvim_get_current_win() ~= win then
            pcall(vim.api.nvim_set_current_win, win)
        end
        if vim.api.nvim_get_mode().mode:match("^i") then
            vim.cmd("stopinsert")
        end
    end)

    -- Closing the float by other means (`:q`, `<C-w>c`, a plugin's cleanup) is
    -- a cancel, same as `q`: no loop, no side effects.
    vim.api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(win),
        once = true,
        callback = function()
            close(state, true)
        end,
    })

    local resize_group = vim.api.nvim_create_augroup("pi-loop-form-" .. buf, { clear = true })
    state.resize_group = resize_group
    vim.api.nvim_create_autocmd("VimResized", {
        group = resize_group,
        callback = function()
            if state.closing or not vim.api.nvim_win_is_valid(state.win) then
                return
            end
            state.width = nil
            render(state)
        end,
    })

    local ok, render_err = pcall(render, state)
    if not ok then
        close(state, true)
        error(render_err, 0)
    end
    return true, nil
end

--- Close every form this module opened and forget all state (test hook).
---@return nil
function M._reset()
    local states = {}
    for _, state in pairs(active) do
        states[#states + 1] = state
    end
    active = {}
    for _, state in ipairs(states) do
        state.closing = true
        if state.resize_group ~= nil then
            pcall(vim.api.nvim_del_augroup_by_id, state.resize_group)
            state.resize_group = nil
        end
        pcall(function()
            if vim.api.nvim_win_is_valid(state.win) then
                vim.api.nvim_win_close(state.win, true)
            end
            if vim.api.nvim_buf_is_valid(state.buf) then
                vim.api.nvim_buf_delete(state.buf, { force = true })
            end
        end)
    end
end

return M
