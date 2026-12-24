--- Read-only session viewer — a floating window that displays the full
--- rendered chat history of a sub-session or of a parent/tab session without
--- taking over the tab's session binding.

local M = {}

local Config = require("pi.config")
local Models = require("pi.models")
local Notify = require("pi.notify")
local StatusDisplay = require("pi.status_display")
local Highlights = require("pi.ui.highlights")
local History = require("pi.ui.chat.history")
local Render = require("pi.ui.render")
local Manifest = require("pi.subsessions.manifest")
local Sessions = require("pi.sessions.manager")
local Read = require("pi.subsessions.read")
local Tasks = require("pi.tasks")
local Vision = require("pi.vision")
local Stats = require("pi.stats")
local TodoToolUi = require("pi.todo.tool_ui")
local Ansi = require("pi.ui.chat.ansi")

---@param text any
---@return string
local function sanitize_text(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (Ansi.strip(text):gsub("[\r\n]+", " "))
end

--- Resolve the transcript path of a loop-round descriptor. Accepts both the
--- `pi.LoopHistoryRound` names (`round_session_id` / `round_session_file`) and
--- the projected `pi.LoopViewRound` names (`session_id` / `session_file`).
---@param round any
---@return string?
local function round_transcript_path(round)
    if type(round) ~= "table" then
        return nil
    end
    for _, key in ipairs({ "round_session_file", "session_file" }) do
        local value = round[key]
        if type(value) == "string" and value ~= "" then
            return value
        end
    end
    return nil
end

--- Resolve the session id of a loop-round descriptor (compatibility and
--- projection names).
---@param round any
---@return string?
local function round_session_id(round)
    if type(round) ~= "table" then
        return nil
    end
    for _, key in ipairs({ "round_session_id", "session_id", "id" }) do
        local value = round[key]
        if type(value) == "string" and value ~= "" then
            return value
        end
    end
    return nil
end

--- Display text of a loop round's iteration (`R4`), or nil when unknown.
---@param value any
---@return string?
local function round_iteration_text(value)
    if type(value) == "number" then
        if value == value and value > 0 then
            return "R" .. tostring(math.floor(value))
        end
        return nil
    end
    if type(value) == "string" and vim.trim(value) ~= "" then
        local trimmed = vim.trim(value)
        if trimmed:match("^R") then
            return trimmed
        end
        return "R" .. trimmed
    end
    return nil
end

--- Numeric sort key of a round descriptor's iteration (`R4` / `4` / `"4"`),
--- or nil when it carries no usable number.
---@param round any
---@return integer?
local function round_sort_key(round)
    if type(round) ~= "table" then
        return nil
    end
    local value = round.iteration
    if type(value) == "number" then
        if value == value and value > 0 then
            return math.floor(value)
        end
        return nil
    end
    if type(value) == "string" then
        local digits = vim.trim(value):match("%d+")
        if digits then
            return tonumber(digits)
        end
    end
    return nil
end

--- Stable identity of a round descriptor: its session id, else its transcript
--- path. Used for de-duplication and for resolving the opened round's index.
---@param round any
---@return string?
local function round_identity(round)
    return round_session_id(round) or round_transcript_path(round)
end

--- Normalise a loop's rounds for paging: keep only descriptors that can
--- actually be opened (session id or transcript path), de-duplicate by
--- identity, and order them oldest -> newest (`[r` walks back, `]r` forward).
--- Rounds without a numeric iteration keep their input order at the head of
--- their bucket only when they cannot be compared, so the newest-first ledger
--- order of the callers is preserved as a tiebreaker.
---@param rounds any
---@return pi.SubsessionViewerRound[]
local function normalize_rounds(rounds)
    local list = {}
    local seen = {}
    local index = 0
    for _, round in ipairs(type(rounds) == "table" and rounds or {}) do
        if type(round) == "table" then
            local identity = round_identity(round)
            if identity ~= nil and seen[identity] == nil then
                seen[identity] = true
                index = index + 1
                list[#list + 1] = { round = round, key = round_sort_key(round), order = index }
            end
        end
    end
    table.sort(list, function(a, b)
        if a.key ~= nil and b.key ~= nil and a.key ~= b.key then
            return a.key < b.key
        end
        if a.key ~= nil and b.key == nil then
            return true
        end
        if a.key == nil and b.key ~= nil then
            return false
        end
        return a.order < b.order
    end)
    local out = {}
    for _, item in ipairs(list) do
        out[#out + 1] = item.round
    end
    return out
end

---@class pi.SubsessionViewerRound
---@field loop_id? string Loop that owns the round
---@field iteration? integer|string Round iteration number (`R<iteration>` in the title)
---@field title? string Display title of the loop round
---@field status? string Last known round status (informational)
---@field status_label? string Display label of the round status (informational)
---@field round_session_id? string Session id of the round transcript
---@field session_id? string Projected round descriptor session id (pi.LoopViewRound)
---@field round_session_file? string Transcript path of the round
---@field session_file? string Compatibility alias / projected round transcript path
---@field id? string Compatibility alias for the round session id
---@field workspace? string Workspace the round ran in
---@field model? pi.ModelRef|string Config shown in the footer when the manifest row is gone
---@field thinking_level? string Thinking config shown in the footer when the manifest row is gone
---@field can_open? boolean Projected openability flag (informational; file/id drive opening)
---@field max_iterations? integer Configured max rounds of the loop (informational)

---@class pi.SubsessionViewerOpts
---@field on_close? fun()
---@field name? string Display-name override (beats manifest entry and JSONL session_info)
---@field cwd? string Workspace whose manifest holds the row (default: locate it)
---@field session_file? string Fallback transcript path when no manifest row exists
---@field round? pi.SubsessionViewerRound Read-only loop-round descriptor; also marks the viewer non-promotable
---@field rounds? pi.SubsessionViewerRound[] Every round of the round's loop (any order), so the preview can page with `[r` / `]r`. Read-only loop rounds only
---@field round_index? integer 1-based position of `round` inside `rounds`; resolved by session id/file when omitted
---@field width? number Width in columns (>=1) or fraction of editor width (<1)
---@field height? number Height in lines (>=1) or fraction of editor height (<1)
---@field border? string|string[] Float border style
---@field statusline? boolean Whether to show statusline in viewer footer
---@field worktree? string Display name of the worktree the viewed session ran in (the `:PiSessions` row's own label). nil falls back to detecting the checkout from the session cwd

---@class pi.SubsessionViewerStatus
---@field model_id string?
---@field model_provider string?
---@field model_base_url? string Backend base URL of the current model (endpoint-ambiguity host suffix)
---@field model_ambiguity_suffix? string Cached provider-disambiguation suffix (`@alias` / `@alias:host`)
---@field model_context_window integer?
---@field model_reasoning boolean?
---@field thinking_level string?
---@field context_tokens integer?
---@field read_only? boolean True while the viewer shows a read-only loop round
---@field round_iteration? integer Round iteration of the displayed loop round
---@field loop_id? string Loop id of the displayed loop round
---@field worktree_name? string Linked worktree the viewed session ran in; renders as the `󰙅 name` footer badge
---@field branch_name? string Branch of the checkout the viewed session ran in (a detached `HEAD` renders its short sha); the `󰘬 name` title badge

-- Module state
---@type integer?
local viewer_win = nil
---@type pi.ChatHistory?
local viewer_history = nil
---@type string?
local viewer_child_id = nil
---@type boolean
local viewer_is_child = false
---@type boolean
local viewer_is_loop_round = false
---@type pi.Session?
local viewer_live_session = nil
---@type string?
local viewer_session_name = nil
---@type boolean
local viewer_loading = false
---@type pi.RpcEvent[]?
local viewer_event_queue = nil
---@type integer
local viewer_tab_counter = -100
---@type fun()?
local viewer_on_close = nil
---@type boolean
local viewer_statusline_enabled = true
-- Title branch badge: the checkout the viewed session ran in, the `HEAD` watcher
-- following it while the float is open, and the identity of what the title
-- currently renders (a repaint is skipped when it did not change).
---@type string?
local viewer_branch_cwd = nil
---@type string?
local viewer_branch_key = nil
---@type fun()?
local viewer_branch_unwatch = nil
---@type pi.SubsessionViewerStatus
local viewer_status = {
    model_id = nil,
    model_provider = nil,
    model_base_url = nil,
    model_ambiguity_suffix = nil,
    model_context_window = nil,
    model_reasoning = nil,
    thinking_level = nil,
    context_tokens = nil,
}
-- Todo display state (footer chunk + `T` panel)
---@type pi.TodoDetails?
local viewer_todo_details = nil
---@type table[]? decoded JSONL entries (dormant viewers, scanned for todos)
local viewer_todo_entries = nil
---@type integer?
local viewer_todo_panel_win = nil
---@type integer?
local viewer_todo_panel_buf = nil
---@type boolean manual `T` close suppresses auto_open until reopened
local viewer_todo_panel_suppressed = false
---@type string|string[]? resolved border of the main float (the panel matches it)
local viewer_border = nil
-- Round paging: the loop's rounds normalised oldest -> newest, the 1-based
-- index of the round on screen, and a monotonic generation bumped by every
-- in-place switch (a stale async reply must not draw into the new round).
---@type pi.SubsessionViewerRound[]
local viewer_rounds = {}
---@type integer?
local viewer_round_index = nil
---@type integer
local viewer_round_generation = 0
--- Namespace for the todo panel's marker-line highlights.
local todo_panel_ns = vim.api.nvim_create_namespace("pi-subsession-viewer-todo")

--- Resolve a dimension (columns/lines) from a config value; values < 1 are
--- fractions of the available space.
---@param value number
---@param available integer
---@return integer
local function resolve_dimension(value, available)
    if value < 1 then
        return math.max(1, math.floor(available * value))
    end
    return math.max(1, math.floor(value))
end

--- Get status line config for a built-in component.
---@param name string
---@return table
local function component_config(name)
    local components = ((Config.options.statusline or {}).components or {})
    local cfg = components[name]
    return type(cfg) == "table" and cfg or {}
end

--- Resolve the viewer todo config with the documented defaults applied
--- defensively (the defaults also live in config.lua; this keeps the viewer
--- working even if a partial user table reaches setup()).
---@return pi.SubagentViewerTodoConfig
local function todo_cfg()
    local subagent_cfg = Config.options.subagent or {}
    local viewer_cfg = subagent_cfg.viewer or {}
    local todo = viewer_cfg.todo or {}
    return {
        enabled = todo.enabled ~= false,
        auto_open = todo.auto_open == true,
        position = todo.position == "above" and "above" or "below",
        height = (type(todo.height) == "number" and todo.height > 0) and todo.height or 0.35,
        max_items = (type(todo.max_items) == "number" and todo.max_items > 0) and todo.max_items or 20,
    }
end

---@param status pi.SubsessionViewerStatus
---@return string[]?
local function build_context_chunk(status)
    local text = nil
    local hl = "PiStatusLine"
    local cfg = component_config("context")
    if status.model_context_window and status.model_context_window > 0 then
        local total = Stats.format_tokens(status.model_context_window)
        if status.context_tokens and status.context_tokens > 0 then
            local pct = (status.context_tokens / status.model_context_window) * 100
            text = string.format("%.1f%%/%s", pct, total)
            if cfg.error and pct > cfg.error then
                hl = "PiStatusLineError"
            elseif cfg.warn and pct > cfg.warn then
                hl = "PiStatusLineWarning"
            end
        else
            text = "?/" .. total
        end
    elseif status.context_tokens and status.context_tokens > 0 then
        text = Stats.format_tokens(status.context_tokens)
    end
    if not text then
        return nil
    end
    local icon = cfg.icon
    if type(icon) == "string" and icon ~= "" then
        text = icon .. " " .. text
    end
    return { text, hl }
end

--- Build the model footer chunk. The provider suffix is attached directly to
--- the model id without a space: `@alias` for `provider = "always"`, or the
--- cached ambiguity suffix in the default `"ambiguous"` mode.
---@param status pi.SubsessionViewerStatus
---@return string[]?
local function build_model_chunk(status)
    if not status.model_id or status.model_id == "" then
        return nil
    end
    local cfg = component_config("model")
    local mode = cfg.provider
    ---@type string?
    local suffix = nil
    if mode == "always" and status.model_provider and status.model_provider ~= "" then
        suffix = StatusDisplay.provider_suffix(status.model_provider)
    elseif
        (mode == "ambiguous" or mode == nil)
        and type(status.model_ambiguity_suffix) == "string"
        and status.model_ambiguity_suffix ~= ""
    then
        suffix = status.model_ambiguity_suffix
    end
    local text = status.model_id .. (suffix or "")
    local icon = cfg.icon
    if type(icon) == "string" and icon ~= "" then
        text = icon .. " " .. text
    end
    return { text, "PiStatusLine" }
end

--- Build the thinking footer chunk using the shared statusline display
--- formatting, so words, icons, and highlights stay identical on both surfaces.
---@param status pi.SubsessionViewerStatus
---@return string[]?
local function build_thinking_chunk(status)
    if not status.thinking_level or status.thinking_level == "" then
        return nil
    end
    local display, hl = StatusDisplay.thinking(status.thinking_level)
    if not display or display == "" then
        return nil
    end
    return { display, hl }
end

--- Whether a todo snapshot describes a non-empty list.
---@param details pi.TodoDetails?
---@return boolean
local function has_todos(details)
    if type(details) ~= "table" or type(details.todos) ~= "table" then
        return false
    end
    local total = type(details.total) == "number" and details.total or #details.todos
    return total > 0
end

--- Footer summary chunk for a todo snapshot: "✓ c/t" once everything is
--- done, "◐ c/t" while something is in progress, "○ c/t" otherwise. nil when
--- there is nothing to show (no details, or an empty list — then the footer
--- stays exactly as it is without the feature).
---@param details pi.TodoDetails?
---@return string[]? chunk { text, highlight }
local function build_todo_chunk(details)
    -- Explicit nil check doubles as LuaLS's narrowing (has_todos is not a
    -- type guard).
    if details == nil or type(details.todos) ~= "table" then
        return nil
    end
    local total = type(details.total) == "number" and details.total or #details.todos
    if total <= 0 then
        return nil
    end
    local completed = type(details.completed) == "number" and details.completed or 0
    if completed >= total then
        return { ("✓ %d/%d"):format(completed, total), "PiTodoDone" }
    end
    for _, todo in ipairs(details.todos) do
        if type(todo) == "table" and todo.status == "in_progress" then
            return { ("◐ %d/%d"):format(completed, total), "PiTodoInProgress" }
        end
    end
    return { ("○ %d/%d"):format(completed, total), "PiTodoPending" }
end

-- Nerd-font worktree glyph, the same one the `:PiSessions` group header, a
-- sub-session row's subtitle and the chat title badge carry.
local WORKTREE_GLYPH = "󰙅"

-- Nerd-font git glyph, the sibling of `WORKTREE_GLYPH`: the same badge the
-- chat's history title puts before its branch (`󰘬 feat/x`).
local BRANCH_GLYPH = "󰘬"

--- Whether the footer carries the worktree badge (`subagent.viewer.worktree`).
--- Default on: the row already names its checkout, so a viewer that hides it
--- again would silently drop information the keypress carried in.
---@return boolean
local function viewer_worktree_enabled()
    local viewer_cfg = (Config.options.subagent or {}).viewer or {}
    return viewer_cfg.worktree ~= false
end

--- Footer badge naming the checkout the viewed session ran in: `󰙅 <name>`.
--- The title only carries the display name and the status, so without this the
--- viewer of a worktree session — or of a child *assigned* another checkout —
--- says nothing about which working tree the conversation actually visited.
--- Styled like the `:PiSessions` worktree header so both read as the same fact.
---@param status pi.SubsessionViewerStatus
---@return string[]? chunk { text, highlight }
local function build_worktree_chunk(status)
    local name = status.worktree_name
    if type(name) ~= "string" or name == "" then
        return nil
    end
    return { WORKTREE_GLYPH .. " " .. name, "PiSessionsListWorktree" }
end

--- Build statusline chunks and plain text for subsession viewer footer.
---@param status pi.SubsessionViewerStatus
---@return string[][]? chunks
---@return string plain
local function format_statusline(status)
    if viewer_statusline_enabled == false then
        return nil, ""
    end

    local items = {}
    -- Which checkout comes first: it is the one part of the footer that never
    -- changes while the session streams, so it stays scannable at a fixed spot
    -- however the token count and model move.
    if viewer_worktree_enabled() then
        local w = build_worktree_chunk(status)
        if w then
            items[#items + 1] = w
        end
    end
    local c = build_context_chunk(status)
    if c then
        items[#items + 1] = c
    end
    local m = build_model_chunk(status)
    if m then
        items[#items + 1] = m
    end
    local th = build_thinking_chunk(status)
    if th then
        items[#items + 1] = th
    end
    -- Todo summary: fixed slot after the statusline components, gated by
    -- subagent.viewer.todo.enabled.
    if todo_cfg().enabled then
        local t = build_todo_chunk(viewer_todo_details)
        if t then
            items[#items + 1] = t
        end
    end

    if #items == 0 then
        return nil, ""
    end

    ---@type string[][]
    local chunks = { { " ", "PiStatusLine" } }
    local plain_parts = {}
    -- Items are separated by the statusline's own " · " separator, with a
    -- single leading/trailing pad space on the whole footer.
    for i, item in ipairs(items) do
        if i > 1 then
            chunks[#chunks + 1] = { " · ", "PiStatusLine" }
            plain_parts[#plain_parts + 1] = " · "
        end
        local text = sanitize_text(item[1])
        chunks[#chunks + 1] = { text, item[2] }
        plain_parts[#plain_parts + 1] = text
    end
    chunks[#chunks + 1] = { " ", "PiStatusLine" }

    local plain = " " .. table.concat(plain_parts, "") .. " "
    return chunks, plain
end

--- Try to find contextWindow for a model across known sessions / cache.
---@param model_id string?
---@param provider string?
---@return integer?
local function resolve_context_window(model_id, provider)
    if not model_id or model_id == "" then
        return nil
    end
    for _, sess in ipairs(Sessions.list_all()) do
        if sess._models_cache and type(sess._models_cache.list) == "table" then
            for _, m in ipairs(sess._models_cache.list) do
                if m.id == model_id and (not provider or m.provider == provider) then
                    if type(m.contextWindow) == "number" and m.contextWindow > 0 then
                        return m.contextWindow
                    end
                end
            end
        end
    end
    return nil
end

--- Resolve the provider-disambiguation suffix for the viewer model by scanning
--- the model lists cached on live sessions by the session manager.
---@param status pi.SubsessionViewerStatus
---@return string?
local function resolve_model_ambiguity(status)
    if not status.model_id or status.model_id == "" then
        return nil
    end
    for _, sess in ipairs(Sessions.list_all()) do
        if sess._models_cache and type(sess._models_cache.list) == "table" then
            local suffix = Models.ambiguity_suffix({
                id = status.model_id,
                provider = status.model_provider,
                baseUrl = status.model_base_url,
            }, sess._models_cache.list)
            if suffix and suffix ~= "" then
                return suffix
            end
        end
    end
    return nil
end

--- Float title text: the session's display name, then the checkout's git branch
--- badge — ` Worker 󰘬 feat/x ` — the same pair, in the same order and glyph, as
--- the chat's own history title. A session whose checkout is not a repository (or
--- whose cwd is unknown) gets no badge and no placeholder.
---
--- Deliberately no run status: `active` / `idle` / `completed` were the session's
--- *liveness*, which the conversation itself already answers (a replay that stops
--- growing, a turn that ends), while `active` also covered a live but idle
--- session — two different states under one word. What the content cannot show is
--- which checkout these edits landed in, so the title carries that instead.
---@param name string
---@return string
local function format_title(name)
    name = sanitize_text(name)
    local branch = viewer_status.branch_name
    if type(branch) == "string" and branch ~= "" then
        return string.format(" %s %s %s ", name, BRANCH_GLYPH, sanitize_text(branch))
    end
    return string.format(" %s ", name)
end

--- Round-paging hint segments for the float title: the older neighbour pinned
--- to the left edge and the newer one to the right edge, so `[r` / `]r` are
--- discoverable without taking the cursor out of the transcript. A boundary
--- renders a dim placeholder instead of a fake round number, and fewer than two
--- rounds (or a non-loop-round view) falls back to the plain centred title.
---@param name string
---@param width integer usable title width in columns
---@param is_loop_round? boolean the view is a loop-round preview (the initial
---        render runs before `viewer_is_loop_round` is assigned, so it must be passed in)
---@return string|table[] title chunk list, or the plain title string
local function build_title(name, width, is_loop_round)
    local plain = format_title(name)
    local count = #viewer_rounds
    local index = viewer_round_index
    local loop_round = is_loop_round == nil and viewer_is_loop_round or is_loop_round
    if not (loop_round and count > 1 and index ~= nil) then
        return plain
    end

    local older = viewer_rounds[index - 1]
    local newer = viewer_rounds[index + 1]
    local left_text = " ‹ " .. (round_iteration_text(older and older.iteration) or "··") .. " "
    local right_text = " " .. (round_iteration_text(newer and newer.iteration) or "··") .. " › "
    local left_hl = older and "PiLoopCardMeta" or "PiLoopConsoleMuted"
    local right_hl = newer and "PiLoopCardMeta" or "PiLoopConsoleMuted"

    local function display(s)
        local ok, n = pcall(vim.fn.strdisplaywidth, s)
        return ok and n or #s
    end

    local left_w = display(left_text)
    local right_w = display(right_text)
    local centre_w = display(plain)
    local available = math.max(0, width - 2)
    local slack = available - left_w - right_w - centre_w
    -- Below this there is no room to hug both edges without crowding the name
    -- out of the title, so the plain title wins.
    if #left_text == 0 or slack < 8 then
        return plain
    end
    local lead = math.floor(slack / 2)
    local trail = slack - lead
    return {
        { left_text, left_hl },
        { string.rep(" ", lead), "" },
        { plain, "FloatTitle" },
        { string.rep(" ", trail), "" },
        { right_text, right_hl },
    }
end

---@param args any
---@return table?
local function normalize_tool_args(args)
    if type(args) == "table" then
        return args
    end
    if type(args) ~= "string" or args == "" then
        return nil
    end
    local ok, decoded = pcall(vim.json.decode, args)
    if ok and type(decoded) == "table" then
        return decoded
    end
    return nil
end

---@param history pi.ChatHistory
---@param replaying boolean
local function set_replaying(history, replaying)
    history._replaying = replaying
    local buf = history:buf()
    if replaying then
        Render.pause_history(buf)
    else
        Render.resume_history(buf)
    end
end

--- Fold one `pi2_bg_task` record into the task registry, containing a failure.
---
--- The fold is a side effect of drawing a transcript, so a raise in the
--- registry must never abort the replay (or the pre-pass) it is part of: it is
--- downgraded to a warning, exactly as the parent's transcript fold does
--- (`sessions/manager.lua`, `fold_bg_task_record`).
---@param record table? transcript entry carrying a pi2_bg_task payload
---@param session_id string? id of the viewed session (task-record ownership)
local function fold_task_record(record, session_id)
    -- `absorb_entry` takes every shape a record has been written in: a `custom`
    -- entry, a `custom_message` entry, the `pi2_bg_tasks_snapshot` digest, or a
    -- `get_messages` message.
    local ok, err = pcall(Tasks.absorb_entry, record, session_id, nil)
    if not ok then
        Notify.warn("Background task record failed: " .. tostring(err))
    end
end

--- Replay structured messages into the viewer's history instance.
--- Mirrors replay_messages from lua/pi/sessions/manager.lua.
---@param history pi.ChatHistory
---@param messages table[]
---@param session_id string? id of the viewed session (task-record ownership)
---@param opts? { live_tail?: boolean } `live_tail = true` (viewed live session only): revive an
---        unfinished tail run as the live open run. Dormant/historical replay leaves it nil/false.
local function replay(history, messages, session_id, opts)
    if not history or not history:buf() or not vim.api.nvim_buf_is_valid(history:buf()) then
        return
    end

    set_replaying(history, true)
    local pending_agent_end = false
    local tool_call_args = {} ---@type table<string, table>
    local tool_names = {} ---@type table<string, string>

    for _, msg in ipairs(messages) do
        local role = msg.role

        -- Flush pending agent_end before a user message
        if pending_agent_end and role == "user" then
            history:on_agent_end()
            pending_agent_end = false
        end

        if role == "user" then
            local text = ""
            local image_count = 0
            if type(msg.content) == "string" then
                text = msg.content
            elseif type(msg.content) == "table" then
                for _, part in ipairs(msg.content) do
                    if type(part) == "string" then
                        text = text .. part
                    elseif type(part) == "table" and part.type == "text" then
                        text = text .. (part.text or "")
                    elseif type(part) == "table" and part.type == "image" then
                        image_count = image_count + 1
                    end
                end
            end

            local parsed = Vision.parse(text)
            if parsed.model then
                if parsed.text ~= "" then
                    history:add_user_message(parsed.text, msg.timestamp, nil)
                end
                history:add_vision_block(parsed.model, parsed.description or "")
            elseif text ~= "" or image_count > 0 then
                history:add_user_message(text, msg.timestamp, image_count > 0 and image_count or nil)
            end
        elseif role == "assistant" then
            local text = ""
            local tool_calls = {} ---@type { id: string, name: string, args: table? }[]
            local thinking_parts = {} ---@type string[]

            if type(msg.content) == "string" then
                text = msg.content
            elseif type(msg.content) == "table" then
                for _, part in ipairs(msg.content) do
                    if type(part) == "string" then
                        text = text .. part
                    elseif type(part) == "table" and part.type == "text" then
                        text = text .. (part.text or "")
                    elseif type(part) == "table" and part.type == "thinking" then
                        local t = part.thinking or ""
                        if t ~= "" then
                            thinking_parts[#thinking_parts + 1] = t
                        end
                    elseif type(part) == "table" and part.type == "toolCall" then
                        local id = part.toolCallId or part.id or ""
                        local name = part.toolName or part.name or "tool"
                        local args = normalize_tool_args(part.arguments or part.args or part.input)
                        tool_calls[#tool_calls + 1] = {
                            id = id,
                            name = name,
                            args = args,
                        }
                    end
                end
            end

            local thinking_text = table.concat(thinking_parts, "\n")
            -- Replay carries the persisted message timing so grouped rendering can
            -- place blocks on the original timeline; `replay = true` marks these
            -- events as reconstructed rather than live (no spinner/duration ticking).
            local started_at = tonumber(msg.timestamp)
            local ended_at = (started_at and type(msg.durationMs) == "number") and (started_at + msg.durationMs) or nil
            if text ~= "" or #tool_calls > 0 or thinking_text ~= "" then
                local tool_only = text == "" and #tool_calls > 0 and thinking_text == ""
                if not (tool_only and pending_agent_end) then
                    if pending_agent_end then
                        -- Mid-turn replay boundary: live fires agent_end only once
                        -- per prompt, so suppress the seal here (the real end comes
                        -- at the true turn boundary or the final flush).
                        history:on_agent_end(nil, { seal_run = false })
                        pending_agent_end = false
                    end
                    history:on_agent_start(msg.timestamp)
                end

                if thinking_text ~= "" then
                    -- Replayed blocks keep their replay timing flags so the history
                    -- renders them unmeasured but anchored at the message's start/end.
                    history:on_thinking_start({
                        unmeasured = true,
                        replay = true,
                        started_at = started_at,
                        ended_at = ended_at,
                    })
                    history:on_thinking_delta(thinking_text)
                    history:on_thinking_end()
                end

                if text ~= "" then
                    history:on_text_delta(text)
                end

                for _, tc in ipairs(tool_calls) do
                    -- Replay passes the assistant message's start so the tool block
                    -- can be ordered against the replayed timeline like live.
                    history:on_tool_start(tc.name, tc.id, tc.args, { replay = true, started_at = started_at })
                    if tc.id ~= "" then
                        tool_names[tc.id] = tc.name
                    end
                    if tc.args then
                        tool_call_args[tc.id] = tc.args
                    end
                end

                if #tool_calls == 0 then
                    history:on_agent_end()
                else
                    pending_agent_end = true
                end
            end
        elseif role == "toolResult" or role == "tool" then
            local tool_call_id = msg.toolCallId or msg.toolUseId or ""
            local tool_name = msg.toolName or tool_names[tool_call_id] or "tool"
            local is_error = msg.isError == true
            -- Replay passes the toolResult timestamp as the completion time.
            history:on_tool_end(tool_name, tool_call_id, msg, is_error, {
                replay = true,
                ended_at = tonumber(msg.timestamp),
            })
        elseif role == "compactionSummary" or role == "compaction_summary" then
            if pending_agent_end then
                history:on_agent_end()
                pending_agent_end = false
            end
            history:append_compaction_summary(msg.summary or "", tonumber(msg.tokensBefore) or 0)
        elseif role == "bashExecution" then
            if pending_agent_end then
                history:on_agent_end()
                pending_agent_end = false
            end
            history:on_bash_replay(msg)
        elseif role == "custom" then
            -- A bg-tasks lifecycle entry renders nothing, but it is where a
            -- task's command is written down: fold it in transcript order so a
            -- `wait_task` / `stop_task` / `task_input` block replayed below
            -- names the command instead of a bare id. `tab` is nil on purpose
            -- — the viewed session is a child, whose rows must never be
            -- attributed to the parent's tabpage. The fold is id-keyed, so a
            -- repeated replay is harmless, and `pending_agent_end` is left
            -- alone: a custom entry is not a conversation turn.
            fold_task_record(msg, session_id)
        end
    end

    if pending_agent_end then
        history:on_agent_end()
    end

    -- A live viewed session may have been captured mid-tool: keep its in-flight
    -- run animating and let later live events land on it. Dormant replay stays
    -- static (`opts.live_tail` is never passed on that path). Queued behind the
    -- replay's scheduled render callbacks so the replayed run already exists.
    if opts and opts.live_tail then
        vim.schedule(function()
            local buf = history:buf()
            if buf and vim.api.nvim_buf_is_valid(buf) then
                history:revive_inflight_run()
            end
        end)
    end

    set_replaying(history, false)

    vim.schedule(function()
        if history and history:win() and vim.api.nvim_win_is_valid(history:win()) then
            history:scroll_to_bottom()
        end
    end)
end

--- Whether a path names a readable file (nil-tolerant: manifest rows and
--- sessions carry optional strings).
---@param path any
---@return string?
local function readable_path(path)
    if type(path) == "string" and path ~= "" and vim.fn.filereadable(path) == 1 then
        return path
    end
    return nil
end

--- Path of the checkout a row was *assigned* (sub-agent isolation), when the
--- row records one.
---@param entry? pi.SubsessionManifestEntry
---@return string?
local function assigned_worktree_path(entry)
    if type(entry) ~= "table" or type(entry.assigned_worktree) ~= "table" then
        return nil
    end
    local path = entry.assigned_worktree.path
    if type(path) == "string" and path ~= "" then
        return path
    end
    return nil
end

--- Workspace a viewed row ran in, when it is recorded but no transcript cwd is
--- available: the worktree the row was *assigned* (sub-agent isolation), else
--- the one it owns. Either lives in another checkout's session directory, so the
--- JSONL cwd is preferred while it exists.
---@param entry? pi.SubsessionManifestEntry
---@return string?
local function recorded_worktree_cwd(entry)
    local assigned = assigned_worktree_path(entry)
    if assigned then
        return assigned
    end
    if type(entry) ~= "table" or type(entry.worktree) ~= "table" then
        return nil
    end
    local path = entry.worktree.path
    if type(path) == "string" and path ~= "" then
        return path
    end
    return nil
end

--- Worktree the viewer badges in its footer, resolved once when the float
--- opens (never from the statusline rebuild path, which runs on every streamed
--- event).
---
--- The row's own label wins: `:PiSessions` already resolved it, an assigned
--- child checkout included. Otherwise the checkout is detected from the cwd the
--- session actually ran in (`Worktree.detect` is a cached, filesystem-only read
--- — no git subprocess — so one call per open is free). Only a *linked*
--- worktree is badged: a session in the repository's main checkout gets no
--- badge, exactly like the chat title's.
---@param opts pi.SubsessionViewerOpts
---@param cwd string? workspace the viewed session ran in
---@return string?
local function resolve_worktree_name(opts, cwd)
    if type(opts.worktree) == "string" and opts.worktree ~= "" then
        return opts.worktree
    end
    if type(cwd) ~= "string" or cwd == "" then
        return nil
    end
    local loaded, Worktree = pcall(require, "pi.worktree")
    if not loaded or type(Worktree) ~= "table" or type(Worktree.detect) ~= "function" then
        return nil
    end
    local ok, info = pcall(Worktree.detect, cwd)
    if not ok or type(info) ~= "table" or info.kind ~= "linked" then
        return nil
    end
    if type(info.name) ~= "string" or info.name == "" then
        return nil
    end
    return info.name
end

--- The git branch module when available: `read` is one cached
--- `pi.worktree.detect` plus one `<git_dir>/HEAD` file read (no subprocess), and
--- `watch` is an fs_event on that same file.
---@return table?
local function branch_module()
    local loaded, mod = pcall(require, "pi.git_branch")
    if loaded and type(mod) == "table" and type(mod.read) == "function" and type(mod.label) == "function" then
        return mod
    end
    return nil
end

--- Branch record of the checkout the viewed session ran in.
---
--- `cwd` is the directory the *session* ran in, never a fallback to Neovim's own:
--- a preview of another session's checkout must not advertise the editor's branch.
--- An unknown cwd therefore means no badge.
---@param cwd string?
---@return pi.GitBranch?
local function read_branch(cwd)
    if type(cwd) ~= "string" or cwd == "" then
        return nil
    end
    local mod = branch_module()
    if not mod then
        return nil
    end
    local ok, info = pcall(mod.read, cwd)
    return ok and info or nil
end

--- Store a branch record as the title badge, repainting only when the rendered
--- label (or the checkout it came from) actually changed — the title is rebuilt
--- at every turn boundary and almost never differs.
---@param info pi.GitBranch?
local function apply_branch(info)
    local mod = branch_module()
    local label = mod and mod.label(info) or nil
    local name = (type(label) == "string" and label ~= "") and label or nil
    local git_dir = type(info) == "table" and type(info.git_dir) == "string" and info.git_dir or ""
    local key = git_dir .. "\0" .. (name or "")
    if key == viewer_branch_key then
        return
    end
    viewer_branch_key = key
    viewer_status.branch_name = name
    M.update_title(viewer_session_name)
end

--- Follow `HEAD` of the viewed session's checkout for the life of the float, so a
--- branch switch (the agent's own `git checkout`, `pi.worktree_branch`, or a
--- terminal next to the editor) updates the title without reopening the preview.
--- Released by `M.close()`: the handle keeps its callback alive.
---@param cwd string?
local function watch_branch(cwd)
    if viewer_branch_unwatch then
        pcall(viewer_branch_unwatch)
        viewer_branch_unwatch = nil
    end
    local mod = branch_module()
    if not mod or type(mod.watch) ~= "function" or type(cwd) ~= "string" or cwd == "" then
        return
    end
    local ok, unsubscribe = pcall(mod.watch, cwd, apply_branch)
    if ok and type(unsubscribe) == "function" then
        viewer_branch_unwatch = unsubscribe
    end
end

--- Re-read the branch at a turn boundary: the `HEAD` watcher is the live path,
--- this is its documented fallback for filesystems that report no fs_event
--- (network mounts, some WSL setups) — the same split the chat title uses.
local function refresh_branch()
    apply_branch(read_branch(viewer_branch_cwd))
end

---@param path string
---@return table[] messages, string? session_name, table status, table[] entries
local function load_messages_from_jsonl(path)
    local file = io.open(path, "r")
    if not file then
        return {}, nil, {}, {}
    end
    ---@type table[]
    local messages = {}
    ---@type table[] every decoded entry, kept raw for todo parsing
    local entries = {}
    ---@type string?
    local session_name = nil
    local status = {}
    for line in file:lines() do
        if line ~= "" then
            local ok, entry = pcall(vim.json.decode, line)
            if ok and type(entry) == "table" then
                entries[#entries + 1] = entry
                local t = entry.type
                if t == "message" and type(entry.message) == "table" then
                    local msg = entry.message
                    messages[#messages + 1] = msg
                    if msg.role == "assistant" then
                        local u = (type(msg.usage) == "table" and msg.usage)
                            or (type(entry.usage) == "table" and entry.usage)
                        if u and (u.input or 0) > 0 then
                            status.context_tokens = (u.input or 0)
                                + (u.output or 0)
                                + (u.cacheRead or 0)
                                + (u.cacheWrite or 0)
                        end
                        local m = msg.model or entry.model or entry.modelId
                        if m and type(m) == "string" and m ~= "" then
                            status.model_id = m
                        end
                        local p = msg.provider or entry.provider
                        if p and type(p) == "string" and p ~= "" then
                            status.model_provider = p
                        end
                    end
                elseif t == "model_change" then
                    local m = entry.modelId or entry.model
                    if m and type(m) == "string" and m ~= "" then
                        status.model_id = m
                    end
                    local p = entry.provider
                    if p and type(p) == "string" and p ~= "" then
                        status.model_provider = p
                    end
                elseif t == "thinking_level_change" then
                    if entry.thinkingLevel and type(entry.thinkingLevel) == "string" then
                        status.thinking_level = entry.thinkingLevel
                    end
                elseif t == "compaction_summary" then
                    messages[#messages + 1] = {
                        role = "compactionSummary",
                        summary = entry.summary or (type(entry.data) == "table" and entry.data.summary) or "",
                        tokensBefore = entry.tokensBefore
                            or (type(entry.data) == "table" and entry.data.tokensBefore)
                            or 0,
                    }
                elseif t == "session_info" and type(entry.name) == "string" and entry.name ~= "" then
                    session_name = entry.name
                elseif t == "session" and type(entry.cwd) == "string" then
                    -- Workspace anchor for path shortening/resolution: a child
                    -- session's cwd is usually a worktree, not ours.
                    status.cwd = entry.cwd
                end
            end
        end
    end
    file:close()
    return messages, session_name, status, entries
end

--- Fold a dormant session's background-task records into the task registry.
---
--- The transcript replayed below holds only `role="message"` conversation
--- entries, while a task's lifecycle lives in `custom` entries — the per-task
--- panel records `reportPanel` appends, the once-per-session
--- `pi2_bg_tasks_snapshot` digest, and, in older files, `custom_message` entries
--- (a `sendMessage` ping) — all keyed by the task id. Folding them in a pre-pass,
--- in file order, therefore cannot mis-order them against the `wait_task` block
--- that names the task, and folding twice is harmless because the fold is
--- id-keyed (a repeated `started` is inert, a terminal record is idempotent).
--- Panel side effects are deliberately absent: opening a viewer must not pop
--- panels.
---@param entries table[] decoded JSONL entries, in file order
---@param session_id string? id of the viewed session (task-record ownership)
local function fold_task_entries(entries, session_id)
    if type(entries) ~= "table" then
        return
    end
    for _, entry in ipairs(entries) do
        if type(entry) == "table" and (entry.type == "custom" or entry.type == "custom_message") then
            fold_task_record(entry, session_id)
        end
    end
end

--- Resolve the current todo snapshot: a live session (RPC running) reads the
--- per-session mirror maintained by pi.todo (sessions/manager.lua routes
--- every todo tool result into it); anything else scans the decoded JSONL
--- entries captured when the viewer opened.
---@param live_session pi.Session? the viewed session, when it is live
---@param entries table[]? decoded JSONL entries (dormant viewers)
---@return pi.TodoDetails?
local function resolve_todo_details(live_session, entries)
    if live_session and live_session.rpc and live_session.rpc:is_running() then
        return require("pi.todo").get(live_session)
    end
    if type(entries) ~= "table" then
        return nil
    end
    return TodoToolUi.details_from_entries(entries)
end

--- Panel content for a todo snapshot: the rendered list, or the one-line
--- "no todos" placeholder when there is nothing to show.
---@param details pi.TodoDetails?
---@param max_items integer
---@return string[]
local function todo_panel_lines(details, max_items)
    local lines = TodoToolUi.format_lines(details, { max_items = max_items })
    if #lines == 0 then
        return { "no todos" }
    end
    for i, line in ipairs(lines) do
        lines[i] = sanitize_text(line)
    end
    return lines
end

-- Inner padding of the panel float: blank lines above/below the content
-- and a blank column on the left (the right side pads itself with empty
-- cells). Width is capped at this fraction of the viewer width, so very
-- long items clip instead of covering the message stream.
local TODO_PANEL_PAD_V = 1
local TODO_PANEL_PAD_H = 1
local TODO_PANEL_MAX_WIDTH = 0.6

--- Buffer lines for the panel: the content framed by vertical padding and
--- indented by the horizontal padding.
---@param lines string[] content lines
---@return string[]
local function pad_todo_panel_lines(lines)
    local padded = {}
    for _ = 1, TODO_PANEL_PAD_V do
        padded[#padded + 1] = ""
    end
    for _, line in ipairs(lines) do
        padded[#padded + 1] = string.rep(" ", TODO_PANEL_PAD_H) .. line
    end
    for _ = 1, TODO_PANEL_PAD_V do
        padded[#padded + 1] = ""
    end
    return padded
end

--- Highlight group for a rendered panel line, keyed by its leading marker
--- (✓ / ◐ / ○) once the horizontal padding is skipped; header and
--- truncation lines keep the default color.
---@param line string
---@return string? group
local function todo_line_hl(line)
    local stripped = line:gsub("^%s+", "")
    if stripped:find("✓", 1, true) == 1 then
        return "PiTodoDone"
    elseif stripped:find("◐", 1, true) == 1 then
        return "PiTodoInProgress"
    elseif stripped:find("○", 1, true) == 1 then
        return "PiTodoPending"
    end
    return nil
end

--- Write panel lines into a scratch buffer and color the marker lines.
---@param buf integer
---@param lines string[]
local function paint_todo_panel_buf(buf, lines)
    vim.bo[buf].modifiable = true
    local padded = pad_todo_panel_lines(lines)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, padded)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, todo_panel_ns, 0, -1)
    for i, line in ipairs(padded) do
        local hl = todo_line_hl(line)
        if hl then
            vim.api.nvim_buf_add_highlight(buf, todo_panel_ns, hl, i - 1, 0, -1)
        end
    end
end

--- Float config for the todo panel, laid over the main viewer window:
--- sized to the padded content (capped at a fraction of the viewer width),
--- anchored to the viewer's right edge and pinned to its bottom (below) or
--- top (above) edge. Non-focusable, one zindex above the main float.
---@param main_cfg table `nvim_win_get_config` of the viewer window
---@param lines string[] panel content
---@param cfg pi.SubagentViewerTodoConfig
---@return table
local function todo_panel_win_config(main_cfg, lines, cfg)
    local main_w = main_cfg.width
    local main_h = main_cfg.height
    local content_w = 1
    for _, line in ipairs(lines) do
        local w = vim.fn.strdisplaywidth(line)
        if w > content_w then
            content_w = w
        end
    end
    local width = math.min(content_w + 2 * TODO_PANEL_PAD_H, math.max(1, math.floor(main_w * TODO_PANEL_MAX_WIDTH)))
    local buf_lines = #lines + 2 * TODO_PANEL_PAD_V
    local height = math.max(1, math.min(buf_lines, math.floor(main_h * cfg.height)))
    local row = cfg.position == "above" and main_cfg.row or (main_cfg.row + main_h - height)
    local col = main_cfg.col + main_w - width
    return {
        relative = "editor",
        row = row,
        col = col,
        width = width,
        height = height,
        style = "minimal",
        border = viewer_border or "rounded",
        focusable = false,
        zindex = (main_cfg.zindex or 50) + 1,
    }
end

--- Whether the todo panel float is currently open and valid.
---@return boolean
local function todo_panel_open()
    return viewer_todo_panel_win ~= nil and vim.api.nvim_win_is_valid(viewer_todo_panel_win)
end

--- Repaint an open todo panel in place: rewrite its buffer (content) and
--- re-fit the float (its height follows the list length).
---@return boolean rendered
local function render_todo_panel()
    local win = viewer_todo_panel_win
    local buf = viewer_todo_panel_buf
    if not win or not vim.api.nvim_win_is_valid(win) then
        return false
    end
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return false
    end
    local cfg = todo_cfg()
    local lines = todo_panel_lines(viewer_todo_details, cfg.max_items)
    paint_todo_panel_buf(buf, lines)
    if viewer_win and vim.api.nvim_win_is_valid(viewer_win) then
        local main_cfg = vim.api.nvim_win_get_config(viewer_win)
        pcall(vim.api.nvim_win_set_config, win, todo_panel_win_config(main_cfg, lines, cfg))
    end
    return true
end

--- Open the todo panel float under/over the viewer window. Never takes
--- focus; opening re-enables auto_open by clearing the manual suppression.
local function open_todo_panel()
    if not viewer_win or not vim.api.nvim_win_is_valid(viewer_win) then
        return
    end
    local cfg = todo_cfg()
    local lines = todo_panel_lines(viewer_todo_details, cfg.max_items)
    local stale = viewer_todo_panel_buf
    if stale and vim.api.nvim_buf_is_valid(stale) then
        pcall(vim.api.nvim_buf_delete, stale, { force = true })
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    paint_todo_panel_buf(buf, lines)
    local main_cfg = vim.api.nvim_win_get_config(viewer_win)
    local ok, win = pcall(vim.api.nvim_open_win, buf, false, todo_panel_win_config(main_cfg, lines, cfg))
    if not ok or not win then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        Notify.error("Failed to open todo panel: " .. tostring(win))
        return
    end
    viewer_todo_panel_buf = buf
    viewer_todo_panel_win = win
    viewer_todo_panel_suppressed = false
    vim.wo[win].wrap = false
    vim.wo[win].winhighlight = Highlights.DIALOG_WINHIGHLIGHT
end

--- Close the todo panel float and buffer, if any. A manual close (from the
--- `T` toggle) marks the panel suppressed so auto_open stays out of the way
--- until it is opened again; the viewer's own teardown passes no flag —
--- after the viewer is gone the suppression carries no meaning.
---@param suppress? boolean
local function close_todo_panel(suppress)
    local win = viewer_todo_panel_win
    local buf = viewer_todo_panel_buf
    viewer_todo_panel_win = nil
    viewer_todo_panel_buf = nil
    if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
    end
    if buf and vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    if suppress then
        viewer_todo_panel_suppressed = true
    end
end

--- Toggle the todo panel float (`T` on the viewer buffer).
local function toggle_todo_panel()
    if todo_panel_open() then
        close_todo_panel(true)
        return
    end
    if not todo_cfg().enabled then
        Notify.warn("Todo display is disabled (subagent.viewer.todo.enabled = false)")
        return
    end
    open_todo_panel()
end

--- Recompute the todo snapshot after a todo tool result: refresh the footer
--- chunk, repaint an open panel in place, and auto-open the panel on the
--- first nil → non-empty transition when configured (unless the user closed
--- it manually with `T`). Deferred via vim.schedule: callers may be RPC
--- callbacks.
local function refresh_todos()
    vim.schedule(function()
        if not M.is_open() then
            return
        end
        local cfg = todo_cfg()
        local previous = viewer_todo_details
        viewer_todo_details = resolve_todo_details(viewer_live_session, viewer_todo_entries)
        M.update_statusline()
        local appeared = not has_todos(previous) and has_todos(viewer_todo_details)
        if todo_panel_open() then
            render_todo_panel()
        elseif cfg.auto_open and appeared and not viewer_todo_panel_suppressed then
            open_todo_panel()
        end
    end)
end

--- A todo refresh is already queued for this tick.
---@type boolean
local todo_refresh_pending = false

--- Coalesce todo refreshes to at most one per event-loop tick.
---
--- One assistant message can carry several overlapping todo calls, so N
--- `tool_execution_end` events land in the same tick; each would recompute the
--- snapshot and repaint the panel. The panel is a snapshot of the final state
--- anyway, so a single refresh per tick is enough (DESIGN.md §5.5).
local function schedule_todo_refresh()
    if todo_refresh_pending then
        return
    end
    todo_refresh_pending = true
    vim.schedule(function()
        todo_refresh_pending = false
        refresh_todos()
    end)
end

--- Close the viewer float and clean up resources.
function M.close()
    viewer_loading = false
    viewer_event_queue = nil
    viewer_session_name = nil
    viewer_child_id = nil
    viewer_is_child = false
    viewer_is_loop_round = false
    viewer_live_session = nil
    viewer_statusline_enabled = true
    viewer_todo_details = nil
    viewer_todo_entries = nil
    viewer_todo_panel_suppressed = false
    viewer_border = nil
    viewer_rounds = {}
    viewer_round_index = nil
    viewer_round_generation = viewer_round_generation + 1
    -- The `HEAD` fs_event handle keeps its callback alive, so a viewer that
    -- skipped this would leave one watcher behind per preview it ever opened.
    if viewer_branch_unwatch then
        pcall(viewer_branch_unwatch)
        viewer_branch_unwatch = nil
    end
    viewer_branch_cwd = nil
    viewer_branch_key = nil
    close_todo_panel()
    viewer_status = {
        model_id = nil,
        model_provider = nil,
        model_base_url = nil,
        model_ambiguity_suffix = nil,
        model_context_window = nil,
        model_reasoning = nil,
        thinking_level = nil,
        context_tokens = nil,
        read_only = nil,
        round_iteration = nil,
        loop_id = nil,
        worktree_name = nil,
    }

    if viewer_win == nil and viewer_history == nil then
        return
    end

    local win = viewer_win
    local hist = viewer_history
    local on_close = viewer_on_close

    viewer_win = nil
    viewer_history = nil
    viewer_on_close = nil

    if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
    end

    if hist then
        hist:set_win(nil)
        hist:clear()
        local buf = hist:buf()
        if buf and vim.api.nvim_buf_is_valid(buf) then
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
    end

    if on_close then
        pcall(on_close)
    end
end

--- Check if viewer is currently open.
---@return boolean
function M.is_open()
    return viewer_win ~= nil and vim.api.nvim_win_is_valid(viewer_win)
end

--- Check if viewer is currently open for a specific child session id.
---@param child_id? string
---@return boolean
function M.is_open_for(child_id)
    return M.is_open() and child_id ~= nil and viewer_child_id == child_id
end

--- Check if the viewer is open for a specific live session object.
--- Robust against id migration (`tmp-N` -> real id): the string gate above goes
--- stale while the object identity is stable.
---@param session pi.Session
---@return boolean
function M.is_open_for_session(session)
    return M.is_open() and session ~= nil and viewer_live_session == session
end

--- True when the viewer is currently displaying `session`, matching either the
--- id captured when it was opened or (after an id migration) the object identity.
---@param session pi.Session?
---@return boolean
local function viewer_shows_session(session)
    if not session then
        return false
    end
    return (session.id ~= nil and M.is_open_for(session.id)) or M.is_open_for_session(session)
end

--- Update the viewer window title (the display name plus the branch badge, and
--- the adjacent-round hints for a round preview).
---@param name? string
function M.update_title(name)
    if not viewer_win or not vim.api.nvim_win_is_valid(viewer_win) then
        return
    end
    if name and name ~= "" then
        viewer_session_name = name
    end
    local title_name = (viewer_session_name and viewer_session_name ~= "") and viewer_session_name
        or (viewer_child_id or "subsession")
    local ok_w, width = pcall(vim.api.nvim_win_get_width, viewer_win)
    pcall(vim.api.nvim_win_set_config, viewer_win, {
        title = build_title(title_name, ok_w and width or vim.o.columns),
        title_pos = "center",
    })
end

--- Update the viewer float footer. The float window's local 'statusline' is
--- deliberately left untouched: under 'laststatus' = 3 (e.g. NvChad) it feeds
--- the global statusline, which would duplicate the footer at the bottom of
--- the screen — and a plain text containing "%" is not a valid statusline
--- expression (E539), so it could even blank the global statusline.
function M.update_statusline()
    if not viewer_win or not vim.api.nvim_win_is_valid(viewer_win) then
        return
    end
    local chunks = format_statusline(viewer_status)
    pcall(vim.api.nvim_win_set_config, viewer_win, {
        footer = (chunks and #chunks > 0) and chunks or "",
        footer_pos = "center",
    })
end

--- Handle a live session event for the active viewer.
---@param session pi.Session
---@param msg pi.RpcEvent
local function handle_live_event(session, msg)
    local history = viewer_history
    if not history then
        return
    end

    local t = msg.type
    if t == "agent_start" then
        history:on_agent_start(nil)
        -- A run is where a branch switch happens (`pi.worktree_branch`, a
        -- `git checkout` in the bash tool): re-read at the boundary as well as
        -- through the watcher.
        refresh_branch()
    elseif t == "message_start" then
        local message = msg.message
        if message and message.role == "user" then
            local text = ""
            local image_count = 0
            if type(message.content) == "string" then
                text = message.content
            elseif type(message.content) == "table" then
                for _, part in ipairs(message.content) do
                    if type(part) == "string" then
                        text = text .. part
                    elseif type(part) == "table" and part.type == "text" then
                        text = text .. (part.text or "")
                    elseif type(part) == "table" and part.type == "image" then
                        image_count = image_count + 1
                    end
                end
            end

            local parsed = Vision.parse(text)
            if parsed.model then
                if parsed.text ~= "" then
                    history:add_user_message(parsed.text, message.timestamp, nil)
                end
                history:add_vision_block(parsed.model, parsed.description or "")
            elseif text ~= "" or image_count > 0 then
                history:add_user_message(text, message.timestamp, image_count > 0 and image_count or nil)
            end
        end
    elseif t == "message_update" then
        local ev = msg.assistantMessageEvent
        if ev then
            if ev.type == "thinking_start" then
                history:on_thinking_start()
            elseif ev.type == "thinking_delta" then
                history:on_thinking_delta(ev.delta or "")
            elseif ev.type == "thinking_end" then
                history:on_thinking_end()
            elseif ev.type == "text_delta" then
                history:on_thinking_end()
                history:on_text_delta(ev.delta or "")
            end
        end
    elseif t == "tool_execution_start" then
        local args = normalize_tool_args(msg.args) or msg.args
        history:on_tool_start(msg.toolName or "tool", msg.toolCallId, args)
    elseif t == "tool_execution_end" then
        -- I1/I2/I3 come from the History instance itself (this viewer reuses
        -- `pi.ui.chat.history`, so the concurrent rendering fixes apply here
        -- unchanged): every block is keyed by `toolCallId` and its footer lands
        -- in its own range whatever order the ends arrive in.
        -- pi 1.1.0+ carries the tool's monotonic duration (ms) as a sibling of
        -- `result` on the event; forward it on the result table so the viewer's
        -- member/block records the duration like the manager path does.
        if type(msg.durationMs) == "number" and type(msg.result) == "table" then
            msg.result.durationMs = msg.durationMs
        end
        history:on_tool_end(msg.toolName or "tool", msg.toolCallId, msg.result, msg.isError)
        if TodoToolUi.is_todo_tool(msg.toolName) then
            -- Coalesced: several overlapping todo calls end in one tick and the
            -- panel only needs the final snapshot.
            schedule_todo_refresh()
        end
    elseif t == "tool_execution_update" then
        history:on_tool_update(msg.toolName or "tool", msg.toolCallId, msg)
    elseif t == "bash_execution_update" or msg.type == "bash_execution_update" then
        history:on_bash_update(msg.id, msg.delta or "")
    elseif t == "message_end" then
        local message = msg.message
        if message and message.role == "assistant" then
            local stop = message.stopReason
            if stop ~= "aborted" and stop ~= "error" and type(message.usage) == "table" then
                local u = message.usage
                if (u.input or 0) > 0 then
                    viewer_status.context_tokens = (u.input or 0)
                        + (u.output or 0)
                        + (u.cacheRead or 0)
                        + (u.cacheWrite or 0)
                    M.update_statusline()
                end
            end
            if stop == "aborted" or stop == "error" then
                local error_message
                if stop == "aborted" then
                    error_message = "[aborted] Operation aborted"
                else
                    error_message = message.errorMessage or "Error"
                end
                if type(history.mark_pending_tools_errored) == "function" then
                    history:mark_pending_tools_errored(error_message)
                end
            end
        end
    elseif t == "agent_end" or t == "agent_settled" then
        history:on_agent_end()
        -- The run is what moves a checkout, so the boundary re-read is here; the
        -- title carries no run status (the transcript answers that).
        refresh_branch()
        M.update_statusline()
    elseif t == "model_change" then
        local model_changed = false
        if msg.modelId then
            if msg.modelId ~= viewer_status.model_id then
                model_changed = true
            end
            viewer_status.model_id = msg.modelId
        end
        if msg.provider then
            if msg.provider ~= viewer_status.model_provider then
                model_changed = true
            end
            viewer_status.model_provider = msg.provider
        end
        if msg.baseUrl then
            if msg.baseUrl ~= viewer_status.model_base_url then
                model_changed = true
            end
            viewer_status.model_base_url = msg.baseUrl
        elseif model_changed then
            viewer_status.model_base_url = nil
        end
        if model_changed then
            viewer_status.model_ambiguity_suffix = nil
        end
        if msg.contextWindow then
            viewer_status.model_context_window = msg.contextWindow
        else
            viewer_status.model_context_window =
                resolve_context_window(viewer_status.model_id, viewer_status.model_provider)
        end
        viewer_status.model_ambiguity_suffix = resolve_model_ambiguity(viewer_status)
        M.update_statusline()
    elseif t == "thinking_level_change" then
        if msg.thinkingLevel then
            viewer_status.thinking_level = msg.thinkingLevel
            M.update_statusline()
        end
    end

    if history:win() and vim.api.nvim_win_is_valid(history:win()) then
        if type(history._maybe_scroll) == "function" then
            history:_maybe_scroll()
        elseif type(history.scroll_to_bottom) == "function" then
            history:scroll_to_bottom()
        end
    end
end

--- Handle a live session event for the active viewer.
---@param session pi.Session
---@param msg pi.RpcEvent
function M.on_session_event(session, msg)
    if not viewer_shows_session(session) then
        return
    end

    if viewer_loading then
        viewer_event_queue = viewer_event_queue or {}
        viewer_event_queue[#viewer_event_queue + 1] = msg
        return
    end

    vim.schedule(function()
        if not viewer_shows_session(session) then
            return
        end
        handle_live_event(session, msg)
    end)
end

--- Get the child_id currently being viewed.
---@return string?
function M.viewed_child_id()
    return M.is_open() and viewer_child_id or nil
end

--- Open the viewer for a session id — a sub-session child (promotable) or a
--- parent/tab session (read-only, jumped to with `<CR>`).
---@param child_id string
---@param opts? pi.SubsessionViewerOpts
function M.open(child_id, opts)
    opts = opts or {}

    -- 1. Close any existing viewer
    M.close()

    -- 2. Look up the child's manifest row. Sub-session rows live in the *parent*
    -- session's workspace manifest, which is not necessarily Neovim's cwd (a tab
    -- can run in a worktree checkout): `opts.cwd` is the hint, otherwise the row
    -- is located across live workspaces and the manifests on disk. A loop-round
    -- descriptor (a row trimmed by loop retention) still opens without a row.
    local round = type(opts.round) == "table" and opts.round or nil
    local opts_session_file = type(opts.session_file) == "string" and opts.session_file ~= "" and opts.session_file
        or nil
    local workspace = type(opts.cwd) == "string" and opts.cwd ~= "" and opts.cwd or nil
    if not workspace and round and type(round.workspace) == "string" and round.workspace ~= "" then
        workspace = round.workspace
    end
    local entry, entry_cwd = Manifest.locate(child_id, workspace)
    workspace = entry_cwd or workspace
    local is_loop_round = round ~= nil or Manifest.is_loop_round(entry)
    local iteration_value = round and round.iteration or nil
    if iteration_value == nil and type(entry) == "table" then
        iteration_value = entry.iteration
    end
    local iteration_tag = round_iteration_text(iteration_value)

    -- Round paging: only a loop round has siblings. Normalise the caller's list
    -- (oldest -> newest) and resolve which entry is on screen; the keymaps are
    -- registered below only when there is more than one to page through.
    viewer_rounds = {}
    viewer_round_index = nil
    if is_loop_round then
        local siblings = normalize_rounds(opts.rounds)
        if #siblings == 0 and round ~= nil then
            siblings = normalize_rounds({ round })
        end
        viewer_rounds = siblings
        if #siblings > 0 then
            local wanted = tonumber(opts.round_index)
            if wanted ~= nil and wanted >= 1 and wanted <= #siblings then
                viewer_round_index = math.floor(wanted)
            else
                local identity = round_identity(round)
                for i, candidate in ipairs(siblings) do
                    if identity ~= nil and round_identity(candidate) == identity then
                        viewer_round_index = i
                        break
                    end
                end
                if viewer_round_index == nil and child_id ~= nil and child_id ~= "" then
                    for i, candidate in ipairs(siblings) do
                        if round_identity(candidate) == child_id then
                            viewer_round_index = i
                            break
                        end
                    end
                end
            end
        end
    end

    -- Name precedence: opts.name > manifest entry name > JSONL session_info >
    -- loop-round descriptor (`<title> · R<iteration>`) > raw id. A loop round
    -- title is always prefixed with `read-only` and carries its round number
    -- and task title (from the descriptor or manifest row).
    ---@type string?
    local entry_name
    if entry and type(entry.name) == "string" and entry.name ~= "" then
        entry_name = entry.name
    end
    ---@type string?
    local opts_name
    if type(opts.name) == "string" and opts.name ~= "" then
        opts_name = opts.name
    end
    ---@type string?
    local round_name
    if round and round.iteration ~= nil then
        local title = type(round.title) == "string" and round.title ~= "" and round.title or nil
        if not title then
            local loop_id = type(round.loop_id) == "string" and round.loop_id ~= "" and round.loop_id or "?"
            title = "loop " .. loop_id
        end
        round_name = title .. " · " .. (iteration_tag or ("R" .. tostring(round.iteration)))
    end
    local base_name = opts_name or entry_name or round_name or child_id
    local name = base_name
    if is_loop_round then
        if iteration_tag and not name:find("· " .. iteration_tag, 1, true) then
            name = name .. " · " .. iteration_tag
        end
        name = "read-only · " .. name
    end

    viewer_status = {
        model_id = nil,
        model_provider = nil,
        model_base_url = nil,
        model_ambiguity_suffix = nil,
        model_context_window = nil,
        model_reasoning = nil,
        thinking_level = nil,
        context_tokens = nil,
        read_only = is_loop_round or nil,
        round_iteration = is_loop_round and tonumber(iteration_value) or nil,
        loop_id = is_loop_round
                and ((round and type(round.loop_id) == "string" and round.loop_id ~= "" and round.loop_id) or (type(
                    entry
                ) == "table" and type(entry.loop_id) == "string" and entry.loop_id ~= "" and entry.loop_id))
            or nil,
        worktree_name = nil,
    }

    if entry and entry.config then
        local cfg = entry.config
        if cfg.model then
            viewer_status.model_id = cfg.model.id
            viewer_status.model_provider = cfg.model.provider
        end
        if cfg.thinking_level then
            viewer_status.thinking_level = cfg.thinking_level
        end
    end
    -- A loop-round descriptor may carry the config a trimmed manifest row lost;
    -- a descriptor with no config leaves the footer fields empty (never errors).
    if round then
        local round_model = round.model
        if type(round_model) == "table" then
            if not viewer_status.model_id and type(round_model.id) == "string" and round_model.id ~= "" then
                viewer_status.model_id = round_model.id
            end
            if
                not viewer_status.model_provider
                and type(round_model.provider) == "string"
                and round_model.provider ~= ""
            then
                viewer_status.model_provider = round_model.provider
            end
        elseif type(round_model) == "string" and round_model ~= "" and not viewer_status.model_id then
            viewer_status.model_id = round_model
        end
        if
            not viewer_status.thinking_level
            and type(round.thinking_level) == "string"
            and round.thinking_level ~= ""
        then
            viewer_status.thinking_level = round.thinking_level
        end
    end

    -- 3. Determine if live (Sessions.get_by_id) or dormant (disk)
    local session = Sessions.get_by_id(child_id)
    if not session and round then
        -- A round descriptor may name the live session while the viewer was
        -- opened by a compatibility id or its transcript path.
        local round_live_id = round_session_id(round)
        if type(round_live_id) == "string" and round_live_id ~= "" then
            session = Sessions.get_by_id(round_live_id)
        end
    end
    local is_live = session ~= nil and session.rpc ~= nil and session.rpc:is_running()
    -- The viewed session's id, resolved once for both paths: a live session's
    -- registry id is the id the viewer was opened for, and a dormant session is
    -- known only by that same id. Background-task records folded by the replay
    -- below are stamped with it.
    local viewed_session_id = (session and session.id) or child_id

    if session then
        local pin = session.pinned_config
        if pin then
            if pin.model then
                viewer_status.model_id = pin.model.id
                viewer_status.model_provider = pin.model.provider
            end
            if pin.thinking_level then
                viewer_status.thinking_level = pin.thinking_level
            end
        end
    end

    -- For dormant sessions, verify the session file exists before opening window
    local dormant_messages = nil
    -- Tool paths replayed into the viewer resolve against the directory the
    -- viewed session ran in, which can differ from Neovim's cwd (a tab-local
    -- cwd, or a session file opened by id).
    local session_cwd = (session and session.cwd) or nil
    if not is_live then
        -- Transcript lookup: the manifest's recorded path first (a child
        -- running in its own worktree keeps its JSONL in *that* workspace's
        -- session directory, which the id lookup scoped to the parent's
        -- workspace cannot see), then a loop-round descriptor's transcript, an
        -- explicit `opts.session_file`, the live session's reported file, then
        -- the id lookup — searched in the assigned checkout before the legacy
        -- parent/live workspace.
        local entry_file = type(entry) == "table" and entry.session_file or nil
        local round_file = round_transcript_path(round)
        local path = readable_path(entry_file)
            or readable_path(round_file)
            or readable_path(opts_session_file)
            or readable_path(session and session.session_file)
        if not path then
            local assigned_cwd = assigned_worktree_path(entry)
            if assigned_cwd then
                path = Read.find_path(child_id, { cwd = assigned_cwd })
            end
        end
        if not path then
            path = Read.find_path(child_id, { cwd = (session and session.cwd) or workspace })
        end
        if not path and vim.fn.filereadable(child_id) == 1 then
            path = child_id
        end
        if not path then
            Notify.warn("Session file not found")
            return
        end
        local msgs, session_name, jsonl_status, entries = load_messages_from_jsonl(path)
        dormant_messages = msgs
        viewer_todo_entries = entries
        -- Task records first: the replayed `wait_task` blocks read their
        -- command from the registry, so the fold has to land before replay.
        fold_task_entries(entries, viewed_session_id)
        local round_workspace = round
                and type(round.workspace) == "string"
                and round.workspace ~= ""
                and round.workspace
            or nil
        session_cwd = (jsonl_status and jsonl_status.cwd)
            or session_cwd
            or recorded_worktree_cwd(entry)
            or round_workspace
        -- The JSONL fallback only applies while no name is known yet.
        if session_name and session_name ~= "" and not opts_name and not entry_name then
            name = session_name
        end
        if jsonl_status then
            -- Descriptor/config fields win over the transcript's recorded
            -- values; the JSONL only fills fields still missing (never blanks).
            if jsonl_status.model_id and not viewer_status.model_id then
                viewer_status.model_id = jsonl_status.model_id
            end
            if jsonl_status.model_provider and not viewer_status.model_provider then
                viewer_status.model_provider = jsonl_status.model_provider
            end
            if jsonl_status.thinking_level and not viewer_status.thinking_level then
                viewer_status.thinking_level = jsonl_status.thinking_level
            end
            if jsonl_status.context_tokens then
                viewer_status.context_tokens = jsonl_status.context_tokens
            end
        end
    end

    if not viewer_status.model_context_window and viewer_status.model_id then
        viewer_status.model_context_window =
            resolve_context_window(viewer_status.model_id, viewer_status.model_provider)
    end
    viewer_status.model_ambiguity_suffix = resolve_model_ambiguity(viewer_status)

    -- Worktree badge: resolved once, from the row's own label or the checkout
    -- the session actually ran in (the transcript cwd is the freshest value —
    -- an owned child checkout can outlive the manifest row's record).
    viewer_status.worktree_name = resolve_worktree_name(opts, session_cwd)

    -- Branch badge for the title, from the same cwd: the linked worktree's own
    -- `HEAD` when the session ran in one, the main checkout's otherwise.
    viewer_branch_cwd = session_cwd
    apply_branch(read_branch(session_cwd))

    -- Todo snapshot for the footer chunk and the `T` panel: the per-session
    -- mirror for a live session, the decoded JSONL entries otherwise.
    viewer_todo_details = resolve_todo_details(is_live and session or nil, viewer_todo_entries)

    -- 4. Create ChatHistory with fake tab id
    viewer_tab_counter = viewer_tab_counter - 1
    local fake_tab = viewer_tab_counter
    local history = History.new(fake_tab)
    if session_cwd then
        history:set_cwd(session_cwd)
    end
    local buf = history:buf()
    vim.bo[buf].bufhidden = "wipe"

    -- 5. Open float window, set keymaps
    local subagent_cfg = Config.options.subagent or {}
    local viewer_cfg = subagent_cfg.viewer or {}
    if opts.statusline ~= nil then
        viewer_statusline_enabled = opts.statusline
    else
        viewer_statusline_enabled = (viewer_cfg.statusline ~= false)
    end

    local raw_w = opts.width or viewer_cfg.width or 0.7
    local raw_h = opts.height or viewer_cfg.height or 0.75
    local border = opts.border or viewer_cfg.border or "rounded"
    viewer_border = border

    local editor_w = vim.o.columns
    local editor_h = vim.o.lines - vim.o.cmdheight - 1
    local total_w = resolve_dimension(raw_w, editor_w)
    local total_h = resolve_dimension(raw_h, editor_h)
    local width = math.max(20, math.min(editor_w - 4, total_w))
    local height = math.max(5, math.min(editor_h - 2, total_h))
    local row = math.max(0, math.floor((editor_h - height) / 2))
    local col = math.floor((editor_w - width) / 2)
    local title = build_title(name, width, is_loop_round)
    local initial_chunks = format_statusline(viewer_status)

    local win_opts = {
        relative = "editor",
        row = row,
        col = col,
        width = width,
        height = height,
        style = "minimal",
        border = border,
        title = title,
        title_pos = "center",
    }
    if viewer_statusline_enabled and initial_chunks and #initial_chunks > 0 then
        win_opts.footer = initial_chunks
        win_opts.footer_pos = "center"
    end

    local win = vim.api.nvim_open_win(buf, true, win_opts)

    viewer_win = win
    viewer_history = history
    viewer_child_id = child_id
    viewer_is_child = type(entry) == "table" and entry.parent_id ~= nil
    viewer_is_loop_round = is_loop_round
    viewer_session_name = name
    viewer_loading = false
    viewer_event_queue = nil
    viewer_on_close = opts.on_close
    history:set_win(win)

    -- Follow the checkout's `HEAD` for as long as the float lives; the
    -- turn-boundary re-read in `handle_live_event` covers filesystems where the
    -- watcher reports nothing.
    watch_branch(session_cwd)

    vim.wo[win].wrap = true
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].foldenable = false
    vim.wo[win].list = false
    vim.wo[win].spell = false
    vim.wo[win].cursorline = false
    vim.wo[win].winhighlight = Highlights.CHAT_HISTORY_WINHIGHLIGHT

    vim.api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(win),
        once = true,
        callback = function()
            M.close()
        end,
    })

    -- Keymaps (buffer-local on the history buffer)
    vim.keymap.set("n", "q", function()
        M.close()
    end, { buffer = buf, nowait = true, desc = "Close subsession viewer" })

    vim.keymap.set("n", "<Esc>", function()
        M.close()
    end, { buffer = buf, nowait = true, desc = "Close subsession viewer" })

    -- Round paging, loop-round previews with siblings only: `[r` walks back to
    -- the older round, `]r` forward to the newer one, both in place (the float,
    -- the buffer and these keymaps survive the switch).
    if is_loop_round and #viewer_rounds > 1 then
        vim.keymap.set("n", "[r", function()
            M.prev_round()
        end, { buffer = buf, nowait = true, desc = "View the older loop round" })
        vim.keymap.set("n", "]r", function()
            M.next_round()
        end, { buffer = buf, nowait = true, desc = "View the newer loop round" })
    end

    -- <CR> promotes a sub-session into the tab, or jumps to the chat of a
    -- parent/tab session. Parent semantics differ: switch_to() sets
    -- view_parent_id on the target and may patch the manifest lineage, so it
    -- must never run for a non-child. Loop rounds are read-only transcript
    -- records (live or dormant): never close the viewer nor rebind the tab.
    vim.keymap.set("n", "<CR>", function()
        if viewer_is_loop_round then
            Notify.info("Loop rounds are read-only; reopen from the loop console or :PiSubView")
            return
        end
        if viewer_is_child then
            M.close()
            require("pi.subsessions").switch_to(child_id, function(ok, err)
                if not ok and err then
                    Notify.error(err)
                end
            end)
            return
        end

        ---@param tab? pi.TabId
        ---@return boolean
        local function valid_tab(tab)
            if not tab then
                return false
            end
            local ok, valid = pcall(vim.api.nvim_tabpage_is_valid, tab)
            if not ok then
                return false
            end
            return valid and true or false
        end

        --- Resolve the tab showing `id`: the session's own tab when attached,
        --- otherwise the tab of one of its children (a detached parent currently
        --- shown through a child view).
        ---@param target pi.Session
        ---@return pi.TabId?
        local function resolve_target_tab(target)
            if valid_tab(target.attached_tab) then
                return target.attached_tab
            end
            if valid_tab(target.tab) then
                return target.tab
            end
            for _, other in ipairs(Sessions.list() or {}) do
                if other.view_parent_id == child_id and valid_tab(other.attached_tab) then
                    return other.attached_tab
                end
            end
            return nil
        end

        -- `viewer_live_session` is the fallback for a live session whose id
        -- migrated while the viewer was open (`get_by_id` no longer finds the
        -- id captured at open time, object identity still resolves).
        local session = Sessions.get_by_id(child_id) or viewer_live_session
        if not session or not session.rpc or not session.rpc:is_running() then
            Notify.warn("Cannot switch: the session process is not running")
            return
        end

        local target_tab = resolve_target_tab(session)
        if not target_tab then
            Notify.warn("Cannot switch: the session is not attached to a tab")
            return
        end

        M.close()
        local switched = pcall(vim.api.nvim_set_current_tabpage, target_tab)
        if not switched then
            Notify.warn("Cannot switch: the session tab is no longer available")
            return
        end

        local bound = Sessions.get_for_tab(target_tab)
        if bound and bound.view_parent_id then
            -- The tab is showing one of this session's children: switch the tab
            -- back to the parent first.
            require("pi.subsessions").switch_to_parent(function(ok, err)
                if not ok then
                    if err then
                        Notify.error(err)
                    end
                    return
                end
                local parent = Sessions.get_for_tab(target_tab)
                if parent and parent.chat then
                    parent.chat:ensure_shown_and_focus_prompt()
                end
            end)
        else
            local target = bound or session
            if target and target.chat then
                target.chat:ensure_shown_and_focus_prompt()
            end
        end
    end, { buffer = buf, nowait = true, desc = "Open this session in chat" })

    vim.keymap.set("n", "<Tab>", function()
        if not history then
            return
        end
        if history:toggle_startup_block() then
            return
        elseif history:toggle_compaction_block() then
            return
        elseif history:toggle_run_block() then
            return
        elseif history:toggle_thinking_block() then
            return
        elseif history:toggle_tool_block() then
            return
        end
    end, { buffer = buf, nowait = true, desc = "Toggle block under cursor" })

    vim.keymap.set("n", "gf", function()
        if not history then
            return
        end
        history:goto_path_at_cursor()
    end, { buffer = buf, nowait = true, desc = "Open file under cursor" })

    vim.keymap.set("n", "T", function()
        toggle_todo_panel()
    end, { buffer = buf, nowait = true, desc = "Toggle todo list" })

    -- 6. Load messages (RPC or JSONL) and replay into ChatHistory
    if is_live and session and session.rpc then
        local current_child = child_id
        local live_session = session
        viewer_live_session = session
        viewer_loading = true
        viewer_event_queue = {}

        session.rpc:send({ type = "get_state" }, function(state_res)
            vim.schedule(function()
                if not M.is_open_for(current_child) and viewer_live_session ~= live_session then
                    return
                end
                local d = state_res.data
                if state_res.success and type(d) == "table" then
                    local m = d.model
                    if type(m) == "table" then
                        viewer_status.model_id = m.id
                        viewer_status.model_provider = m.provider
                        viewer_status.model_base_url = (type(m.baseUrl) == "string" and m.baseUrl ~= "") and m.baseUrl
                            or nil
                        viewer_status.model_context_window = m.contextWindow
                        viewer_status.model_reasoning = m.reasoning == true
                    end
                    if d.thinkingLevel then
                        viewer_status.thinking_level = d.thinkingLevel
                    end
                    viewer_status.model_ambiguity_suffix = resolve_model_ambiguity(viewer_status)
                    M.update_statusline()
                end
            end)
        end)

        local sent = session.rpc:send({ type = "get_messages" }, function(res)
            vim.schedule(function()
                if
                    viewer_history ~= history
                    or not M.is_open()
                    or (viewer_child_id ~= current_child and viewer_live_session ~= live_session)
                then
                    return
                end
                if not res.success then
                    viewer_loading = false
                    viewer_event_queue = nil
                    local err = res.error or "Failed to load subsession messages"
                    Notify.error(err)
                    return
                end
                local messages = (res.data or {}).messages or {}
                for _, msg in ipairs(messages) do
                    if msg.role == "assistant" then
                        local u = msg.usage
                        if type(u) == "table" and (u.input or 0) > 0 then
                            viewer_status.context_tokens = (u.input or 0)
                                + (u.output or 0)
                                + (u.cacheRead or 0)
                                + (u.cacheWrite or 0)
                        end
                        if msg.model and not viewer_status.model_id then
                            viewer_status.model_id = msg.model
                        end
                        if msg.provider and not viewer_status.model_provider then
                            viewer_status.model_provider = msg.provider
                        end
                    end
                end
                if not viewer_status.model_context_window and viewer_status.model_id then
                    viewer_status.model_context_window =
                        resolve_context_window(viewer_status.model_id, viewer_status.model_provider)
                end
                viewer_status.model_ambiguity_suffix = resolve_model_ambiguity(viewer_status)
                M.update_statusline()
                replay(history, messages, viewed_session_id, {
                    live_tail = session ~= nil and session._detached_busy == true,
                })
                -- Flush queued live events one tick later, after replay's own
                -- scheduled structural callbacks (on_tool_start / the
                -- on_agent_end seal / revive_inflight_run) have landed. A queued
                -- abort/error message_end flushed synchronously here would call
                -- mark_pending_tools_errored() before the replayed run exists
                -- and be dropped, leaving revive to reopen the run as live.
                -- Keeping viewer_loading true until then queues events arriving
                -- in this gap behind the existing ones (same order as manager's
                -- reattach_view: revive first, then finish_view_rebuild).
                vim.schedule(function()
                    if
                        viewer_history ~= history
                        or not M.is_open()
                        or (not M.is_open_for(current_child) and viewer_live_session ~= live_session)
                    then
                        -- Closed or replaced by a newer Viewer.open (which
                        -- already reset loading/queue): do not touch the new
                        -- viewer's state.
                        return
                    end
                    viewer_loading = false
                    local queue = viewer_event_queue or {}
                    viewer_event_queue = nil
                    for _, queued_msg in ipairs(queue) do
                        if
                            viewer_history ~= history
                            or (not M.is_open_for(current_child) and viewer_live_session ~= live_session)
                        then
                            break
                        end
                        handle_live_event(session, queued_msg)
                    end
                end)
            end)
        end)
        if not sent then
            viewer_loading = false
            viewer_event_queue = nil
            Notify.error("Failed to request messages from subsession RPC")
        end
    else
        replay(history, dormant_messages or {}, viewed_session_id)
    end
end

--- Switch the preview to the round at `target` (1-based, oldest -> newest)
--- WITHOUT closing or reopening the float: the window, buffer and keymaps stay
--- put, only the transcript is replaced. Bumped generation keeps a stale async
--- reply from drawing into the round that replaced it.
---@param target integer
---@return boolean switched
local function switch_round(target)
    if not M.is_open() or not viewer_history then
        return false
    end
    if not viewer_is_loop_round then
        return false
    end
    if target < 1 or target > #viewer_rounds then
        return false
    end
    if target == viewer_round_index then
        return true
    end
    local round = viewer_rounds[target]
    if type(round) ~= "table" then
        return false
    end
    local path = readable_path(round_transcript_path(round))
    if not path then
        Notify.warn("Round transcript not found")
        return false
    end

    viewer_round_generation = viewer_round_generation + 1
    local gen = viewer_round_generation

    local msgs, _session_name, jsonl_status, entries = load_messages_from_jsonl(path)
    if gen ~= viewer_round_generation then
        return false
    end

    viewer_round_index = target
    local session_id = round_session_id(round) or viewer_child_id
    viewer_child_id = session_id
    viewer_todo_entries = entries
    fold_task_entries(entries, session_id)

    -- Footer metadata: the descriptor wins, the transcript only fills blanks.
    viewer_status.read_only = true
    viewer_status.round_iteration = tonumber(round.iteration) or viewer_status.round_iteration
    if type(round.loop_id) == "string" and round.loop_id ~= "" then
        viewer_status.loop_id = round.loop_id
    end
    local model = round.model
    if type(model) == "table" then
        if type(model.id) == "string" and model.id ~= "" then
            viewer_status.model_id = model.id
        end
        if type(model.provider) == "string" and model.provider ~= "" then
            viewer_status.model_provider = model.provider
        end
    elseif type(model) == "string" and model ~= "" then
        viewer_status.model_id = model
    end
    if type(round.thinking_level) == "string" and round.thinking_level ~= "" then
        viewer_status.thinking_level = round.thinking_level
    end
    if type(jsonl_status) == "table" then
        if jsonl_status.context_tokens then
            viewer_status.context_tokens = jsonl_status.context_tokens
        end
        if jsonl_status.model_id and not viewer_status.model_id then
            viewer_status.model_id = jsonl_status.model_id
        end
        if jsonl_status.model_provider and not viewer_status.model_provider then
            viewer_status.model_provider = jsonl_status.model_provider
        end
    end
    viewer_todo_details = resolve_todo_details(nil, entries)

    local history = viewer_history
    history:clear()
    local cwd = type(round.workspace) == "string" and round.workspace ~= "" and round.workspace or nil
    cwd = (type(jsonl_status) == "table" and type(jsonl_status.cwd) == "string" and jsonl_status.cwd ~= "")
            and jsonl_status.cwd
        or cwd
    if cwd then
        history:set_cwd(cwd)
    end
    replay(history, msgs or {}, session_id)
    if gen ~= viewer_round_generation then
        return false
    end

    M.update_title(viewer_session_name)
    M.update_statusline()
    return true
end

--- Page to the newer round (`]r`); a no-op that notifies at the newest one.
---@return boolean switched
function M.next_round()
    if not viewer_is_loop_round or #viewer_rounds < 2 or viewer_round_index == nil then
        return false
    end
    if viewer_round_index >= #viewer_rounds then
        Notify.info("Already at the newest round")
        return false
    end
    return switch_round(viewer_round_index + 1)
end

--- Page to the older round (`[r`); a no-op that notifies at the oldest one.
---@return boolean switched
function M.prev_round()
    if not viewer_is_loop_round or #viewer_rounds < 2 or viewer_round_index == nil then
        return false
    end
    if viewer_round_index <= 1 then
        Notify.info("Already at the oldest round")
        return false
    end
    return switch_round(viewer_round_index - 1)
end

--- Open the read-only viewer for a loop-round descriptor.
---
--- Accepts a `pi.LoopHistoryRound`-shaped table (`round_session_id` /
--- `round_session_file`) or the compatibility shape (`id` / `session_file`).
--- The viewer is always non-promotable for a round: a missing manifest row (loop
--- retention trimmed it) is fine while the transcript path is known.
---
--- `opts.rounds` carries the loop's other rounds so the preview can page with
--- `[r` / `]r`; `opts.round_index` names the opened round's position inside it
--- (resolved by session id or transcript path when omitted).
---@param round pi.SubsessionViewerRound
---@param opts? pi.SubsessionViewerOpts
function M.open_round(round, opts)
    if type(round) ~= "table" then
        return
    end
    opts = opts or {}
    local round_id = round_session_id(round) or round_transcript_path(round) or ""
    local merged = vim.tbl_extend("force", opts, {
        round = round,
        cwd = opts.cwd or (type(round.workspace) == "string" and round.workspace ~= "" and round.workspace or nil),
        name = opts.name or nil,
    })
    return M.open(round_id, merged)
end

-- Test hooks
---@return integer?
function M._win()
    return viewer_win
end

--- Test hook: 1-based index of the round on screen (oldest -> newest).
---@return integer?
function M._round_index()
    return viewer_round_index
end

--- Test hook: the normalised round list, oldest -> newest, as iteration labels.
---@return string[]
function M._rounds()
    local out = {}
    for _, round in ipairs(viewer_rounds) do
        out[#out + 1] = round_iteration_text(round.iteration) or "?"
    end
    return out
end

--- Test hook: whether `[r` / `]r` are available in the current preview.
---@return boolean
function M._round_nav_available()
    return viewer_is_loop_round and #viewer_rounds > 1 and viewer_round_index ~= nil
end

---@return pi.ChatHistory?
function M._history()
    return viewer_history
end

---@param history pi.ChatHistory
---@param messages table[]
---@param session_id? string id of the viewed session (task-record ownership)
---@param opts? { live_tail?: boolean } same as `replay`
function M._replay(history, messages, session_id, opts)
    replay(history, messages, session_id, opts)
end

---@param path string
---@return table[] messages, string? session_name, table? status, table[]? entries
function M._load_messages_from_jsonl(path)
    return load_messages_from_jsonl(path)
end

---@return boolean
function M._loading()
    return viewer_loading
end

---@return pi.RpcEvent[]?
function M._event_queue()
    return viewer_event_queue
end

---@return pi.SubsessionViewerStatus
function M._status()
    return viewer_status
end

---@param status? pi.SubsessionViewerStatus
---@return string[][]? chunks, string plain
function M._format_statusline(status)
    return format_statusline(status or viewer_status)
end

-- Todo test hooks
---@return pi.TodoDetails?
function M._todo_details()
    return viewer_todo_details
end

--- Test hook: resolve a todo snapshot without touching viewer state.
---@param live_session pi.Session?
---@param entries table[]?
---@return pi.TodoDetails?
function M._resolve_todo_details(live_session, entries)
    return resolve_todo_details(live_session, entries)
end

--- Test hook: the footer summary chunk for a snapshot.
---@param details pi.TodoDetails?
---@return string[]? chunk
function M._todo_chunk(details)
    return build_todo_chunk(details)
end

--- Test hook: the panel content lines for a snapshot.
---@param details pi.TodoDetails?
---@param max_items? integer
---@return string[] lines
function M._todo_panel_lines(details, max_items)
    return todo_panel_lines(details, max_items or todo_cfg().max_items)
end

--- Test hook: the highlight group for a rendered panel line.
---@param line string
---@return string? group
function M._todo_line_hl(line)
    return todo_line_hl(line)
end

---@return integer?
function M._todo_panel_win()
    return viewer_todo_panel_win
end

---@return boolean
function M._todo_panel_suppressed()
    return viewer_todo_panel_suppressed
end

return M
