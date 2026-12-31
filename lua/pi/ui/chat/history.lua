--- Chat history buffer — message rendering and scrolling.

---@class pi.ChatHistory
---@field _buf integer
---@field _win integer?
---@field _tab pi.TabId
---@field _scroll_scheduled boolean
---@field _auto_follow boolean whether streaming pins the window to the bottom (user cursor movement toggles it)
---@field _pending_cursor integer[]? landing spot of our last programmatic cursor move (CursorMoved guard)
---@field _status_extmark_id integer? (dead, kept for compat)
---@field _status_virt_line_count integer
---@field _status_text string?
---@field _status_start_time number?
---@field _status_listener fun(model: pi.StatusLineBusy?)? Pushes the busy display model to the prompt statusline
---@field _status_tools integer? last `tools` count pushed in the busy model (nil for 0/1)
---@field _queue_listener fun(count: integer)? Pushes the pending queue count to the prompt statusline
---@field _spinner_frames string[]
---@field _spinner_rate integer
---@field _spinner_index integer
---@field _spinner_timer uv.uv_timer_t?
---@field _agent_text_chunks string[]?
---@field _prose_tail? string
---@field _first_delta boolean
---@field _agent_start_time number?
---@field _show_thinking boolean
---@field _is_thinking boolean
---@field _needs_separator boolean (dead: written by legacy renderers, never read)
---@field _needs_breathing_line boolean last-event hint that the buffer ends on a structural block's tail row
---@field _caption? { id: integer, text: string } the system-note caption the next block may glue to (see `_caption_ends_content`)
---@field _tool_seq integer monotonic tool-block emission sequence (start arrival order)
---@field _thinking_accum pi.ThinkingAccum?
---@field _thinking_blocks pi.ThinkingBlock[]
---@field _tool_blocks table<string, pi.ToolBlock>
---@field _compaction_blocks pi.CompactionBlock[]
---@field _blocks_expanded boolean
---@field _placeholder_extmark integer?
---@field _placeholder_mode? "loading"
---@field _has_conversation_content boolean
---@field _startup_block_line_count integer
---@field _startup_block_expanded boolean
---@field _startup_block_expanded_lines? string[]
---@field _startup_block_expanded_marks? pi.HighlightMark[]
---@field _startup_block_compact_lines? string[]
---@field _startup_block_compact_marks? pi.HighlightMark[]
---@field _startup_timestamp integer?
---@field _startup_sections pi.StartupSection[]
---@field _startup_loaded boolean whether startup data has been fetched at least once
---@field _startup_errors pi.SystemErrorEntry[]
---@field _pending_queue pi.PendingQueueEntry[]
---@field _pending_queue_extmark_id integer? (dead, kept for compat)
---@field _pending_block_extmark integer? first row of the real-line pending block at the buffer end
---@field _replaying boolean
---@field _cwd string? workspace cwd: base for shortening displayed tool paths and resolving them (see pi.path)
---@field _agent_text_start_row integer?
---@field _agent_label_rendered boolean grouped mode: the assistant label of this turn is already on screen
---@field _pending_agent_segment boolean grouped mode: the next content row opens a label-less assistant segment
---@field _segment_start_row integer? grouped mode: first content row of the current assistant segment
---@field _run pi.HistoryRun? grouped mode: the open (unsealed) run of thinking/tool events
---@field _runs pi.HistoryRun[] grouped mode: every run rendered in this buffer (toggles, copy)
---@field _active_thinking_run pi.HistoryRun? grouped mode: run owning the thinking block that is streaming
---@field _last_sealed_run pi.HistoryRun? grouped mode: most recently sealed run, for trailing-thinking backfill (scheme C)
---@field _current_turn_first_agent_response_extmark_id integer?
---@field _current_turn_last_agent_response_extmark_id integer?
---@field _turn_anchors integer[] extmark ids of the user label rows, one per turn, in render order
---@field _user_blocks pi.UserBlock[] right-aligned user blocks, kept so a window resize can re-pad them
---@field _realign_pending boolean a realign pass is already queued for the next tick
---@field _run_realign_pending boolean a hidden-run pinned refresh is already queued for the next tick
---@field _realign_aucmd? integer WinResized/VimResized watcher (created with the first right-aligned block or pinned run)
---@field _grouped_member_replay? boolean scratch replay flag: render grouped-member failure footers while classic
---@field _entries pi.HistoryEntry[] rendered messages in append order (copy source)
---@field _text_batches pi.TextBatch[] sealed/open text-delta batches, one per structural boundary
---@field _ansi_text_tail string trailing partial escape carried across streamed text deltas
---@field _ansi_helper_tail string trailing partial escape held by the direct write helpers
---@field _loop_self_paced boolean current turn is a self-paced loop turn (assistant markers hidden)
---@field _loop_stream_pending string held trailing marker candidate of the self-paced assistant stream
---@field _loop_stream_marker_count integer marker prefixes observed in emitted text of the current stream
---@field _structural_inflight integer structural dispatches whose callback has not run yet
---@field _pending_thinking table<integer, string[]> coalesced thinking deltas awaiting flush, keyed by block generation
---@field _pending_bash table<string, string[]> coalesced bash output chunks by block id
---@field _pending_tool_updates table<string, pi.RpcEvent> latest tool live-update per tool call
---@field _bash_start_pending table<string, true> bash blocks whose start callback is queued
---@field _tool_start_pending table<string, true> tool blocks whose start callback is queued
---@field _stream_timer uv.uv_timer_t?
---@field _thinking_requested integer? generation of the thinking block whose start callback is queued
---@field _thinking_gen integer generation counter for thinking blocks (deltas are attributed per generation)
---@field _unmeasured_thinking table<integer, true> generations replayed without timing data (header shows no duration)
local History = {}
History.__index = History

--- Milliseconds between streamed-content flushes. Rapid RPC deltas (text,
--- thinking, bash output, tool live updates) accumulate and are written to
--- the buffer at most once per interval instead of once per delta: every
--- buffer write dirties the screen, so per-delta writes cost roughly one
--- redraw per delta at model streaming rates. Tests may lower this.
History._stream_flush_ms = 30

---@class pi.MdTable
---@field start_row integer 0-indexed first row in the buffer
---@field end_row integer 0-indexed last row in the buffer (inclusive)
---@field header string[] header cell texts (trimmed)
---@field aligns ("left"|"center"|"right")[] per-column alignment
---@field rows string[][] data rows, each a list of cell texts
---@field widths integer[] display width per column

---@class pi.TextBatch
---@field deltas string[] coalesced text deltas in this batch
---@field anchor? integer extmark id captured at seal time, cleared on pop

---@class pi.ToolBlock
---@field tool_name string
---@field icon_extmark integer
---@field name_extmark? integer marks tool name highlight (inline tools)
---@field detail_extmark? integer marks the subdued detail span of an inline row
---@field inline_detail? string flattened detail text written on an inline row (rewritten by `inline_result_text`)
---@field inline_detail_start? integer byte col where an inline row's "  <detail>" span begins
---@field spinner_extmark? integer marks spinner virt_text on header
---@field tail_extmark? integer marks last row of block after on_start; used for positional insertion in on_tool_end
---@field live_update_extmark? integer marks first row of live partial output
---@field live_update_end_extmark? integer zero-width mark at the exclusive end of the live region (the region is anchored by extmarks, never by a remembered row count)
---@field live_update_line_count? integer number of live partial output rows (kept for diagnostics only; never used to bound a deletion)
---@field seq? integer emission sequence (1-based, `tool_execution_start` arrival order); rows render in this order and completion order never moves one
---@field output_extmark? integer
---@field end_extmark? integer
---@field end_hl_group? string highlight applied to the block's end/border row
---@field tool_input? table
---@field inline? boolean
---@field finished? boolean
---@field duration_ms? number pi 1.1.0+ monotonic tool execution time in ms (absent on older pi / legacy records)
---@field expanded? boolean
---@field expanded_inner_lines? string[]
---@field expanded_inner_extmarks? table[]
---@field collapsed_inner_lines? string[]
---@field collapsed_specs? string[]
---@field header_prefix? string actual header prefix rendered by `_render_tool_start` (fold or indent)
---@field run? pi.HistoryRun grouped mode: the run this block is a member of
---@field run_member? pi.HistoryRunMember grouped mode: this block's member record

---@class pi.ThinkingAccum
---@field lines string[]
---@field gen integer generation of the block this accumulator belongs to
---@field measured boolean whether the elapsed time is a live measurement (false for replayed blocks)
---@field anchor? integer
---@field start_time number
---@field buf_lines integer
---@field virt_id? integer extmark id of the streaming thinking preview
---@field header_text? string rendered header text of the thinking block
---@field leading_blank boolean whether the block starts with a blank row above its header
---@field member? pi.HistoryRunMember deferred member owning this accumulator
---@field backfill_run? pi.HistoryRun scheme C: sealed run a trailing thinking block counts into at end

---@class pi.ThinkingBlock
---@field header string
---@field lines string[]
---@field anchor integer
---@field line_count integer
---@field visible boolean
---@field expanded? boolean
---@field leading_blank? boolean nil/true = a blank row sits above the header; false = header is the anchor row
---@field run? pi.HistoryRun grouped mode: the run this block is a member of

--- One member of a run: a thinking block or a tool call, in render order.
---@class pi.HistoryRunMember
---@field type "thinking"|"tool"
---@field name? string tool name (tool members)
---@field input? table tool call arguments (tool members)
---@field is_error? boolean tool finished as a failure
---@field result? table tool result payload, used for the pinned failure row
---@field started_at? number epoch ms when a replayed tool member started (feeds replay run duration)
---@field ended_at? number epoch ms when a replayed tool member ended
---@field id? string tool call id (tool members)
---@field seq? integer emission sequence (tool members)
---@field duration_ms? number tool execution time ms
---@field finished? boolean tool end recorded
---@field run? pi.HistoryRun owning run
---@field thinking? { header: string, lines: string[], text: string, visible: boolean, expanded: boolean } deferred thinking content

--- A maximal run of consecutive thinking/tool events (grouped render, see
--- `assistant_render`). The buffer holds `[summary row][inner rows...]`; the
--- inner rows are the pinned one-line view while `hidden`, and the original
--- member blocks while expanded. `expanded_inner_lines`/`_marks` are the
--- saved expanded view that `<Tab>` restores, captured with extmark ids so
--- every member block keeps a working structure (`icon_extmark`,
--- `end_extmark`, thinking `anchor`/`virt_id`, ...) across a collapse swap.
---@class pi.HistoryRun
---@field summary_extmark integer? zero-width extmark at col 0 of the summary row
---@field summary_hl integer[] highlight extmark ids on the summary row
---@field summary_spin? integer extmark id of the inline spinner frame after the fold glyph (live runs only)
---@field end_extmark integer? zero-width single-line extmark on the last inner row (summary row when empty)
---@field steps integer thinking blocks + tool calls in the run
---@field tool_names string[] tool names in call order (feeds `Tools.run_breakdown`)
---@field thoughts integer number of thinking blocks
---@field failed integer number of failed tool calls
---@field t0 number? hrtime seconds of the first member (live runs only; nil for replay)
---@field replay? boolean true for a replayed run: timing derives from assistant message bounds, never hrtime
---@field start_ms? number earliest epoch ms assistant-message start observed on a replay run
---@field end_ms? number latest epoch ms assistant-message end observed on a replay run
---@field elapsed_ms number run wall time so far, milliseconds
---@field aborted? boolean true when the run was closed by an abort (duration omitted)
---@field members pi.HistoryRunMember[]
---@field expanded boolean the member blocks are the visible state
---@field hidden boolean the pinned view currently occupies the inner rows
---@field sealed boolean no further members can join this run
---@field expanded_inner_lines string[]? saved full inner rows
---@field expanded_inner_marks table[]? saved inner extmarks, with ids, rows relative to the first inner row
---@field collapsed_inner_lines string[]? pinned rows currently rendered
---@field pinned_paths? table<integer, string> row offset (0 = first inner row) -> absolute path of a file row
---@field pinned_width? integer history width the currently pinned rows were built for
---@field has_snapshot? boolean the saved expanded view is valid (captured or materialized)
---@field active_thinking? boolean live grouped run: a thinking block is streaming right now
---@field active_tools? table<string, pi.HistoryRunActiveTool> live grouped run: calls executing right now, keyed by tool_call_id
---@field live_lines? integer extmark id of the live activity `virt_lines` below the summary row
---@field live_key? string last activity text drawn, so an identical redraw is skipped
---@field empty_thinking_only? boolean sole member is an empty thinking block: discard the run at seal instead of freezing it

--- One executing tool call of a live run, as the live activity row names it.
---@class pi.HistoryRunActiveTool
---@field name string tool name
---@field display_name? string flattened display name (same string the tool's own block header shows)
---@field detail? string flattened argument detail (the same string the inline row shows)
---@field seq integer emission sequence; rows are ordered oldest-first

---@class pi.CompactionBlock
---@field summary string
---@field tokens_before integer
---@field anchor integer
---@field line_count integer
---@field expanded boolean
---@field meta? pi.CompactionRecord Rich record from the compaction event; absent on replayed/legacy sessions

---@class pi.PendingQueueEntry
---@field queue_type "steer"|"follow_up"
---@field text string
---@field expanded_text string
---@field image_count? integer
---@field images? table[] RPC image payloads, cached so a deleted entry's queue-mates can be re-enqueued with attachments intact

---@class pi.ChatErrorOpts
---@field pad_top? boolean
---@field pad_bottom? boolean
---@field notice? boolean Render a neutral notice instead of an error: the compaction label as the prefix, the `PiCompactionHint` highlight and no alarm rail. For outcomes that are not failures (a cancelled or a finished compaction).

--- One rendered message, kept so the copy key (`copy.key`, default `gy`) and
--- `:PiCopy` can return the SOURCE text instead of the rendered rows (markdown
--- tables are drawn as box art, user bodies are indented two spaces, collapsed
--- tool blocks keep only a tail).
--- The anchor is an extmark in `entry_ns`, so it survives streaming inserts,
--- block expand/collapse and compaction-block rewrites.
---@class pi.HistoryEntry
---@field kind "user"|"assistant"
---@field anchor integer
---@field text? string nil while an assistant message is still streaming

--- What the cursor (or a `:PiCopy` range) resolves to.
---@class pi.CopyTarget
---@field kind "user"|"assistant"|"tool"|"thinking"|"compaction"|"run"|"messages"
---@field text string source text (markdown for messages, body for a tool block)
---@field start_row integer 0-indexed first buffer row of the target
---@field end_row integer 0-indexed last buffer row of the target (inclusive)
---@field count? integer messages covered (only for kind = "messages")

---@class pi.HighlightMark
---@field row integer
---@field col_start integer
---@field col_end integer
---@field hl string

local Ft = require("pi.filetypes")
local Config = require("pi.config")
local TurnRate = require("pi.turn_rate")
local Path = require("pi.path")
local Tools = require("pi.ui.chat.tools")
local Stats = require("pi.stats")
local Ansi = require("pi.ui.chat.ansi")
local Render = require("pi.ui.render")
local Text = require("pi.ui.chat.text")
local Mentions = require("pi.ui.chat.mentions")

local ns = vim.api.nvim_create_namespace("pi-chat")

--- Monotonic scratch buffer/tab id for deferred run materialization.
local scratch_seq = 0

-- Turn anchors get their own namespace on purpose: `ns` is cleared by row range
-- throughout the render code (tool-block expand/collapse, live updates, footer
-- redraws), and an anchor swallowed by such a clear would silently drop a turn
-- from `[[` / `]]` navigation. Nothing else writes here.
local turn_ns = vim.api.nvim_create_namespace("pi-chat-turn")

-- Message-entry anchors for the copy feature (`gy` / `:PiCopy`) get their own
-- namespace for the same reason as `turn_ns`: render code clears `ns` over row
-- ranges (tool expand/collapse, live updates, footer redraws), and an entry
-- anchor swallowed by such a clear would silently break copying for the rest of
-- the session.
local entry_ns = vim.api.nvim_create_namespace("pi-chat-entry")

-- Anchors for right-aligned user blocks get their own namespace for the same
-- reason as `turn_ns` / `entry_ns`: the render code clears `ns` over row ranges
-- (tool-block expand/collapse, live updates, footer redraws), and a swallowed
-- anchor would silently stop a block from being re-padded on resize.
local align_ns = vim.api.nvim_create_namespace("pi-chat-user-align")

-- Resize watcher group for right-aligned user blocks. One watcher per History,
-- created with the first right-aligned block (the default left alignment pays
-- nothing).
local align_group = vim.api.nvim_create_augroup("PiHistoryUserAlign", { clear = false })

local STARTUP_HL_PRIORITY = 200

-- CursorMoved watchers for the auto-follow state, one per History buffer.
local follow_group = vim.api.nvim_create_augroup("PiHistoryScrollFollow", { clear = false })

---@return integer
local function now_ms()
    return os.time() * 1000
end

---@param value integer
---@return string
local function format_number(value)
    local formatted = tostring(value)
    while true do
        local next_value, count = formatted:gsub("^(-?%d+)(%d%d%d)", "%1,%2")
        formatted = next_value
        if count == 0 then
            return formatted
        end
    end
end

--- Sanitize one display string destined for a single buffer row: strip ANSI
--- escapes / C0 controls and flatten any embedded newline (a buffer line item
--- may not contain one). `Ansi.strip` is idempotent for escape-free text.
---@param text any
---@return string
local function sanitize_line(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (Ansi.strip(text):gsub("[\r\n]+", " "))
end

---@param image_count integer
---@return string
local function format_attachment_info(image_count)
    local icon = sanitize_line(Config.options.labels.attachments)
    return image_count == 1 and (icon .. " 1 image attached") or (icon .. " %d images attached"):format(image_count)
end

--- Sanitize every line written through a History write helper. Line count is
--- preserved one-for-one; returns the input table untouched when it is clean.
---@param lines string[]
---@return string[]
local function sanitize_lines(lines)
    local out = nil
    for i = 1, #lines do
        local line = lines[i]
        local clean = Ansi.strip(line)
        if out then
            out[i] = clean
        elseif clean ~= line then
            out = {}
            for j = 1, i - 1 do
                out[j] = lines[j]
            end
            out[i] = clean
        end
    end
    return out or lines
end

--- Split `text` into a complete prefix and a trailing, unterminated ANSI
--- escape sequence (if any). Streaming producers can slice an escape across
--- deltas; holding the tail lets the next delta complete it instead of having
--- `Ansi.strip` swallow it and leak the remainder as visible text.
---@param text string
---@return string prefix
---@return string tail
local function split_incomplete_ansi(text)
    local n = #text
    local pos = 1
    while pos <= n do
        local start = text:find("\27", pos, true)
        if not start then
            return text, ""
        end
        local i = start
        local next_byte = text:byte(i + 1)
        local len = 1
        if next_byte == nil then
            return text:sub(1, start - 1), text:sub(start)
        elseif next_byte == 0x5b then -- CSI
            local j = i + 2
            local complete = false
            while j <= n do
                local c = text:byte(j)
                if c >= 0x40 and c <= 0x7e then
                    len = j - i + 1
                    complete = true
                    break
                end
                if not ((c >= 0x30 and c <= 0x3f) or (c >= 0x20 and c <= 0x2f)) then
                    len = 1
                    complete = true
                    break
                end
                j = j + 1
            end
            if not complete then
                return text:sub(1, start - 1), text:sub(start)
            end
        elseif
            next_byte == 0x5d
            or next_byte == 0x50
            or next_byte == 0x58
            or next_byte == 0x5e
            or next_byte == 0x5f
        then
            -- OSC (']') and DCS/SOS/PM/APC ('P','X','^','_') terminate with
            -- BEL/0x9c (OSC) or ST (ESC \ or 0x9c).
            local string_terminated = next_byte == 0x5d
            local j = i + 2
            local complete = false
            while j <= n do
                local c = text:byte(j)
                if c == 0x9c or (string_terminated and c == 0x07) then
                    len = j - i + 1
                    complete = true
                    break
                end
                if c == 0x1b and text:byte(j + 1) == 0x5c then
                    len = j - i + 2
                    complete = true
                    break
                end
                j = j + 1
            end
            if not complete then
                return text:sub(1, start - 1), text:sub(start)
            end
        elseif next_byte >= 0x20 and next_byte <= 0x2f then
            if text:byte(i + 2) == nil then
                return text:sub(1, start - 1), text:sub(start)
            end
            len = 3
        elseif next_byte >= 0x30 and next_byte <= 0x7e then
            len = 2
        end
        pos = start + len
    end
    return text, ""
end

--- Extmark details copied across a collapse swap. Extmark ids are excluded on
--- purpose: the caller re-applies them explicitly.
local CAPTURE_OPTS_KEYS = {
    "hl_group",
    "virt_text",
    "virt_text_pos",
    "virt_text_win_col",
    "hl_mode",
    "priority",
    "end_col",
    "line_hl_group",
    "hl_eol",
    -- Gravity decides whether an anchor stays put when text is inserted AT its
    -- position. A restored thinking anchor without it drifts to the end of a
    -- member block that grows in place, so its next collapse targets the wrong
    -- rows.
    "right_gravity",
    "end_right_gravity",
    "virt_lines",
    "virt_lines_above",
    "sign_text",
    "sign_hl_group",
    "conceal",
    "spell",
}

--- Capture extmarks in a row range KEEPING their ids (rows relative to
--- start_row). The run collapse swap restores these with the same ids, so
--- every member block's saved anchors stay addressable.
---@param buf integer
---@param ns_id integer
---@param start_row integer 0-indexed inclusive
---@param end_row integer 0-indexed inclusive
---@return table[]
local function capture_marks_with_ids(buf, ns_id, start_row, end_row)
    if end_row < start_row then
        return {}
    end
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns_id, { start_row, 0 }, { end_row, -1 }, { details = true })
    local result = {}
    for _, m in ipairs(marks) do
        local details = m[4] or {}
        local opts = {}
        for _, key in ipairs(CAPTURE_OPTS_KEYS) do
            if details[key] ~= nil then
                opts[key] = details[key]
            end
        end
        if details.end_row then
            opts.end_row = details.end_row - start_row -- relative
        end
        result[#result + 1] = { id = m[1], row = m[2] - start_row, col = m[3], opts = opts }
    end
    return result
end

--- Restore marks captured by `capture_marks_with_ids`, offset by base_row and
--- recreated under their original ids (pcall: a dead id must not abort the
--- whole restore).
---@param buf integer
---@param ns_id integer
---@param base_row integer 0-indexed
---@param saved table[]
local function restore_marks_with_ids(buf, ns_id, base_row, saved)
    for _, em in ipairs(saved or {}) do
        local opts = vim.deepcopy(em.opts)
        if opts.end_row then
            opts.end_row = base_row + opts.end_row
        end
        if em.id then
            opts.id = em.id
        end
        pcall(vim.api.nvim_buf_set_extmark, buf, ns_id, base_row + em.row, em.col, opts)
    end
end

--- Capture extmarks in a row range (positions saved relative to start_row).
---@param buf integer
---@param ns_id integer
---@param start_row integer 0-indexed inclusive
---@param end_row integer 0-indexed inclusive
---@return table[]
local function capture_extmarks(buf, ns_id, start_row, end_row)
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns_id, { start_row, 0 }, { end_row, -1 }, { details = true })
    local result = {}
    for _, m in ipairs(marks) do
        local details = m[4] or {}
        local opts = {}
        for _, key in ipairs({
            "hl_group",
            "virt_text",
            "virt_text_pos",
            "hl_mode",
            "priority",
            "end_col",
            "line_hl_group",
            "hl_eol",
        }) do
            if details[key] ~= nil then
                opts[key] = details[key]
            end
        end
        if details.end_row then
            opts.end_row = details.end_row - start_row -- relative
        end
        result[#result + 1] = { row = m[2] - start_row, col = m[3], opts = opts }
    end
    return result
end

--- Restore previously captured extmarks offset by base_row.
---@param buf integer
---@param ns_id integer
---@param base_row integer 0-indexed
---@param saved table[]
local function restore_extmarks(buf, ns_id, base_row, saved)
    for _, em in ipairs(saved) do
        local opts = vim.deepcopy(em.opts)
        if opts.end_row then
            opts.end_row = base_row + opts.end_row
        end
        pcall(vim.api.nvim_buf_set_extmark, buf, ns_id, base_row + em.row, em.col, opts)
    end
end

--- ANSI span marks among captured extmarks (see ui/chat/ansi.lua).
---
--- A collapsed block duplicates the expanded output tail, so its SGR spans are
--- copied across by row content rather than re-lexed: the raw escape bytes are
--- gone from the buffer once rendered.
---@param saved table[]
---@return pi.AnsiMark[]
local function ansi_marks_of(saved)
    local out = {}
    for _, em in ipairs(saved) do
        local hl = em.opts and em.opts.hl_group
        if type(hl) == "string" and hl:match("^PiAnsi") then
            out[#out + 1] = { row = em.row, col = em.col, end_col = em.opts.end_col or em.col, hl_group = hl }
        end
    end
    return out
end

--- Re-apply mapped ANSI spans onto a collapsed block's rows.
---@param history pi.ChatHistory
---@param base_row integer 0-indexed first row of the collapsed region
---@param marks pi.AnsiMark[] rows relative to base_row
local function apply_mapped_ansi(history, base_row, marks)
    for _, m in ipairs(marks) do
        pcall(vim.api.nvim_buf_set_extmark, history:buf(), history:ns(), base_row + m.row, m.col, {
            end_col = m.end_col,
            hl_group = m.hl_group,
            priority = Ansi.PRIORITY,
        })
    end
end

--- Re-anchor a tool block's footer extmark as a *single-line* mark.
---
--- nvim_buf_set_lines() shifts the footer row when the inner region is
--- replaced, and Neovim's boundary gravity can mutate the zero-width footer
--- extmark into a multi-line one (end_row = 1, spanning past the buffer end).
--- A later clear_namespace(inner_start, footer_row) then deletes that
--- multi-line mark, which breaks the next expand/collapse toggle (the footer
--- row can no longer be resolved).  Forcing the mark back to a single line
--- after every such set_lines keeps the anchor stable across round-trips.
---@param history pi.ChatHistory
---@param block pi.ToolBlock
---@param footer_row integer 0-indexed row the footer now lives on
local function reanchor_end_extmark(history, block, footer_row)
    if not block or not block.end_extmark then
        return
    end
    local buf = history:buf()
    local line = vim.api.nvim_buf_get_lines(buf, footer_row, footer_row + 1, false)[1] or ""
    vim.api.nvim_buf_set_extmark(buf, ns, footer_row, 0, {
        id = block.end_extmark,
        end_col = #line,
        hl_group = block.end_hl_group,
        line_hl_group = "PiToolBody",
    })
end

---@class pi.SpinnerDef
---@field refresh_rate integer ms between frames
---@field frames string[]
local spinner = {
    classic = {
        refresh_rate = 80,
        frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
    },
    robot = {
        refresh_rate = 300,
        frames = {
            "󰚩",
            "󱙺",
            "󱚝",
            "󱚞",
            "󱚟",
            "󱚠",
            "󱚡",
            "󱚢",
            "󱚣",
            "󱚤",
            "󱚟",
            "󱚠",
            "󱜙",
            "󱜚",
            "󱚥",
            "󱚦",
        },
    },
    compaction = {
        refresh_rate = 400,
        frames = {
            "󰏗",
            "󰏖",
            "󱧕",
            "󱧘",
        },
    },
}

--- Format an epoch-ms timestamp for display
---@param ts number epoch milliseconds
---@return string
local function format_time(ts)
    local secs = math.floor(ts / 1000)
    return tostring(os.date(Config.options.timestamp_format, secs)) --[[@as string]]
end

---@param name string
local function wipe_stale_buf(name)
    local existing = vim.fn.bufnr(name)
    if existing ~= -1 then
        vim.api.nvim_buf_delete(existing, { force = true })
    end
end

--- Markdown tables

--- Parse cells from a pipe-delimited markdown table row.
---@param line string
---@return string[]
local function parse_table_cells(line)
    local inner = vim.trim(line):match("^|(.+)|$")
    if not inner then
        return {}
    end
    local cells = vim.split(inner, "|", { plain = true })
    for i, cell in ipairs(cells) do
        cells[i] = vim.trim(cell)
    end
    return cells
end

--- Try to parse a contiguous block of lines as a markdown table.
---@param lines string[]
---@param buf_start_row integer 0-indexed buffer row of the first line
---@return pi.MdTable?
local function parse_table(lines, buf_start_row)
    if #lines < 3 then
        return nil
    end
    local header = parse_table_cells(lines[1])
    local ncols = #header
    if ncols == 0 then
        return nil
    end
    local sep_cells = parse_table_cells(lines[2])
    if #sep_cells ~= ncols then
        return nil
    end
    local aligns = {}
    for _, cell in ipairs(sep_cells) do
        if not cell:match("^:?%-+:?$") then
            return nil
        end
        local l = cell:sub(1, 1) == ":"
        local r = cell:sub(-1) == ":"
        if l and r then
            aligns[#aligns + 1] = "center"
        elseif r then
            aligns[#aligns + 1] = "right"
        else
            aligns[#aligns + 1] = "left"
        end
    end
    local data_rows = {}
    for i = 3, #lines do
        local cells = parse_table_cells(lines[i])
        local row = {}
        for j = 1, ncols do
            row[j] = cells[j] or ""
        end
        data_rows[#data_rows + 1] = row
    end
    -- Column widths: max display width across header + all data rows
    local widths = {}
    for j = 1, ncols do
        widths[j] = vim.fn.strdisplaywidth(header[j])
    end
    for _, row in ipairs(data_rows) do
        for j = 1, ncols do
            widths[j] = math.max(widths[j], vim.fn.strdisplaywidth(row[j]))
        end
    end
    for j = 1, ncols do
        widths[j] = math.max(widths[j], 1)
    end
    return {
        start_row = buf_start_row,
        end_row = buf_start_row + #lines - 1,
        header = header,
        aligns = aligns,
        rows = data_rows,
        widths = widths,
    }
end

--- Pad or align a cell string to a given display width.
---@param text string
---@param width integer target display width
---@param align "left"|"center"|"right"
---@return string
local function align_table_cell(text, width, align)
    local pad = width - vim.fn.strdisplaywidth(text)
    if pad <= 0 then
        return text
    end
    if align == "right" then
        return string.rep(" ", pad) .. text
    elseif align == "center" then
        local l = math.floor(pad / 2)
        return string.rep(" ", l) .. text .. string.rep(" ", pad - l)
    end
    return text .. string.rep(" ", pad)
end

--- Build a horizontal border line with box-drawing characters.
---@param widths integer[]
---@param left string corner/tee glyph
---@param mid string intersection glyph
---@param right string corner/tee glyph
---@param fill string horizontal fill glyph
---@return string
local function table_border(widths, left, mid, right, fill)
    local parts = { left }
    for i, w in ipairs(widths) do
        parts[#parts + 1] = string.rep(fill, w + 2) -- +2 for cell padding
        if i < #widths then
            parts[#parts + 1] = mid
        end
    end
    parts[#parts + 1] = right
    return table.concat(parts)
end

--- Build a data/header row line with box-drawing pipe characters.
---@param cells string[]
---@param widths integer[]
---@param aligns ("left"|"center"|"right")[]
---@return string
local function table_row(cells, widths, aligns)
    local parts = { "│" }
    for i, cell in ipairs(cells) do
        parts[#parts + 1] = " " .. align_table_cell(cell, widths[i], aligns[i] or "left") .. " │"
    end
    return table.concat(parts)
end

--- Apply PiTableBorder highlight to every │ character in a buffer line.
---@param buf integer
---@param ns_id integer
---@param row integer 0-indexed
---@param line string
local function highlight_table_pipes(buf, ns_id, row, line)
    local pipe = "│"
    local pos = 1
    while true do
        local s, e = line:find(pipe, pos, true)
        if not s then
            break
        end
        vim.api.nvim_buf_set_extmark(buf, ns_id, row, s - 1, {
            end_col = e,
            hl_group = "PiTableBorder",
            priority = 200,
        })
        pos = e + 1
    end
end

---@param tab pi.TabId
---@return pi.ChatHistory
function History.new(tab)
    local self = setmetatable({}, History)
    self._win = nil
    self._tab = tab
    self._scroll_scheduled = false
    self._auto_follow = true
    self._pending_cursor = nil
    self._status_extmark_id = nil
    self._status_text = nil
    self._status_start_time = nil
    self._status_listener = nil
    self._status_tools = nil
    self._queue_listener = nil
    self._spinner_index = 1
    self._spinner_timer = nil
    self:_pick_spinner()
    self._agent_text_chunks = nil
    self._first_delta = false
    self._agent_start_time = nil
    self._show_thinking = Config.options.show_thinking
    self._is_thinking = false
    self._needs_separator = false
    self._needs_breathing_line = false
    self._caption = nil
    self._thinking_accum = nil
    self._thinking_blocks = {}
    self._tool_blocks = {}
    self._tool_seq = 0
    self._bash_blocks = {}
    self._bash_replay_counter = 0
    self._compaction_blocks = {}
    self._blocks_expanded = false
    self._cwd = nil
    self._placeholder_extmark = nil
    self._placeholder_mode = nil
    self._has_conversation_content = false
    self._startup_block_line_count = 0
    self._startup_block_expanded = Config.options.expand_startup_details
    self._startup_block_expanded_lines = nil
    self._startup_block_expanded_marks = nil
    self._startup_block_compact_lines = nil
    self._startup_block_compact_marks = nil
    self._startup_timestamp = nil
    self._startup_sections = {}
    self._startup_loaded = false
    self._startup_errors = {}
    self._pending_queue = {}
    self._vision_pending = nil
    self._vision_block_seq = 0
    self._pending_queue_extmark_id = nil
    self._pending_block_extmark = nil
    self._status_virt_line_count = 0
    self._replaying = false
    self._agent_text_start_row = nil
    self._agent_label_rendered = false
    self._pending_agent_segment = false
    self._segment_start_row = nil
    self._run = nil
    self._runs = {}
    self._active_thinking_run = nil
    self._last_sealed_run = nil
    self._current_turn_first_agent_response_extmark_id = nil
    self._current_turn_last_agent_response_extmark_id = nil
    self._turn_anchors = {}
    self._user_blocks = {}
    self._realign_pending = false
    self._run_realign_pending = false
    self._realign_aucmd = nil
    self._entries = {}
    self._loop_event_seen = {}
    self._loop_cards = {}
    self._text_batches = { { deltas = {} } } -- invariant: always ends with one open batch
    self._ansi_text_tail = ""
    self._ansi_helper_tail = ""
    self._loop_self_paced = false
    self._loop_stream_pending = ""
    self._loop_stream_marker_count = 0
    self._structural_inflight = 0
    self._pending_thinking = {}
    self._pending_bash = {}
    self._pending_tool_updates = {}
    self._bash_start_pending = {}
    self._tool_start_pending = {}
    self._stream_timer = nil
    self._thinking_requested = nil
    self._thinking_gen = 0
    self._unmeasured_thinking = {}

    local panel = Config.options.panels.history
    local name = panel.name and panel.name(tab) or ("π-chat | " .. tab)
    wipe_stale_buf(name)
    self._buf = vim.api.nvim_create_buf(false, true)
    vim.bo[self._buf].buftype = "nofile"
    vim.bo[self._buf].filetype = Ft.history
    vim.bo[self._buf].swapfile = false
    vim.bo[self._buf].bufhidden = "hide"
    vim.bo[self._buf].modifiable = false
    vim.api.nvim_buf_set_name(self._buf, name)

    -- Optional richer markdown rendering (no-op for the builtin engine).
    Render.attach_history(self._buf)

    -- Follow state: user cursor movement in the history window toggles
    -- auto-follow (see _on_cursor_moved). Buffer-local, so it dies with
    -- the buffer.
    vim.api.nvim_create_autocmd("CursorMoved", {
        group = follow_group,
        buffer = self._buf,
        callback = function()
            self:_on_cursor_moved()
        end,
    })

    return self
end

---@param fn fun()
function History:_with_modifiable(fn)
    vim.bo[self._buf].modifiable = true
    -- Buffer edits can drag the window cursor (insertion at the cursor
    -- position moves it; line replacement clamps it). The cursor belongs
    -- to the user (or to our own pending scroll), so hold it in place.
    local restore ---@type integer[]?
    if self._win and vim.api.nvim_win_is_valid(self._win) then
        local cursor_ok, pos = pcall(vim.api.nvim_win_get_cursor, self._win)
        if cursor_ok then
            restore = pos
        end
    end
    local ok, err = pcall(fn)
    if restore then
        pcall(vim.api.nvim_win_set_cursor, self._win, restore)
        -- If the edit itself moved the cursor (a shrink clamps the restore
        -- to the new last line; an insertion at the cursor position drags
        -- it), the drift expectation must move with it: re-park the pending
        -- cursor at the real position, otherwise _should_auto_scroll reads
        -- our own edit as user movement and silently detaches follow (#91).
        local now_ok, now = pcall(vim.api.nvim_win_get_cursor, self._win)
        if now_ok and (now[1] ~= restore[1] or now[2] ~= restore[2]) then
            self._pending_cursor = now
        end
    end
    vim.bo[self._buf].modifiable = false
    if not ok then
        error(err)
    end
end

--- Whether streaming should pin the history window to the bottom.
---
--- Following is explicit state, not cursor proximity: auto-scroll itself
--- parks the cursor at the bottom, so a proximity check cannot tell "pinned
--- by the plugin" from "the user wants to read here". Any user cursor
--- movement away from the last line disables following; returning to the
--- last line re-enables it (see _on_cursor_moved).
---@return boolean
function History:_should_auto_scroll()
    if not self._win or not vim.api.nvim_win_is_valid(self._win) then
        return false
    end
    if not self._auto_follow then
        return false
    end
    -- Lazy drift check: while following, the cursor is parked where our
    -- last scroll left it. Any drift is user movement that CursorMoved has
    -- not (yet) reported — notably in headless contexts where the event
    -- never fires. Detach instead of snapping the user back.
    local pending = self._pending_cursor
    if pending then
        local cursor = vim.api.nvim_win_get_cursor(self._win)
        if cursor[1] ~= pending[1] or cursor[2] ~= pending[2] then
            self._auto_follow = false
            self._pending_cursor = nil
            return false
        end
    end
    return true
end

function History:_maybe_scroll()
    if not self:_should_auto_scroll() then
        return
    end
    if self._scroll_scheduled then
        return
    end
    self._scroll_scheduled = true
    vim.schedule(function()
        self._scroll_scheduled = false
        -- Re-check: the user may have moved away between scheduling and now.
        if self:_should_auto_scroll() then
            self:_scroll_to_bottom()
        end
    end)
end

--- Scroll to the last line with cursor at bottom of the window.
---
--- Pins the follow state: the cursor ends up at the bottom by our own hand,
--- so following stays on until the user moves away.
function History:_scroll_to_bottom()
    if not self._win or not vim.api.nvim_win_is_valid(self._win) then
        return
    end
    vim.api.nvim_win_call(self._win, function()
        -- G=last line, 0=col 1, zb=redraw with cursor at bottom. The pending
        -- block is real lines, so the last line IS the queue preview.
        vim.cmd("normal! G0zb")
    end)
    self._auto_follow = true
    -- Remember where we parked the cursor so _on_cursor_moved can tell our
    -- own move apart from the user's.
    self._pending_cursor = vim.api.nvim_win_get_cursor(self._win)
end

--- CursorMoved handler: the cursor moved in the history window.
---
--- Programmatic moves record their landing spot in _pending_cursor; a match
--- is our own move and leaves the follow state untouched. Anything else is
--- user intent: follow only while the cursor sits on the last line.
function History:_on_cursor_moved()
    if not self._win or vim.api.nvim_get_current_win() ~= self._win then
        return
    end
    local cursor = vim.api.nvim_win_get_cursor(self._win)
    local pending = self._pending_cursor
    self._pending_cursor = nil
    if pending and cursor[1] == pending[1] and cursor[2] == pending[2] then
        return
    end
    local total = vim.api.nvim_buf_line_count(self._buf)
    self._auto_follow = cursor[1] >= total
end

local DEFAULT_SCROLL_LINES = 15

--- Scroll the history window by a number of lines.
---@param direction "up"|"down"
---@param lines? integer lines to scroll (default 15)
function History:scroll(direction, lines)
    if not self._win or not vim.api.nvim_win_is_valid(self._win) then
        return
    end
    local count = lines or DEFAULT_SCROLL_LINES
    local key = direction == "up" and "\x19" or "\x05"
    vim.api.nvim_win_call(self._win, function()
        vim.cmd("normal! " .. count .. key)
    end)
    -- Explicit navigation from the prompt: peeking up detaches from the
    -- stream; scrolling down re-attaches once the cursor is back on the
    -- last line. Record the landing spot so _on_cursor_moved treats the
    -- move as ours.
    local cursor = vim.api.nvim_win_get_cursor(self._win)
    self._pending_cursor = cursor
    local total = vim.api.nvim_buf_line_count(self._buf)
    if direction == "up" then
        self._auto_follow = false
    elseif cursor[1] >= total then
        self._auto_follow = true
    end
end

--- Scroll the history window to the bottom (most recent message).
function History:scroll_to_bottom()
    self:_scroll_to_bottom()
end

--- Move the history window's cursor to a buffer row and put it at the top.
---
--- Focus stays where it is (`nvim_win_call` never changes the current window), so
--- this works while the user is typing in the prompt. The jump is a navigation
--- move, not following: it detaches from the stream until the cursor comes back
--- to the bottom, and records the landing spot so `_on_cursor_moved` can tell our
--- move apart from the user's.
---@param row integer 0-indexed target row
function History:_jump_to_row(row)
    if not self._win or not vim.api.nvim_win_is_valid(self._win) then
        return
    end
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    local last = vim.api.nvim_buf_line_count(self._buf) - 1
    row = math.max(0, math.min(row, last))
    vim.api.nvim_win_call(self._win, function()
        -- `m'` puts the pre-jump position on the jumplist, so <C-o> / <C-i>
        -- walk back through turn jumps the way they do through any other jump.
        vim.cmd("normal! m'")
        vim.api.nvim_win_set_cursor(self._win, { row + 1, 0 })
        vim.cmd("normal! zt")
    end)
    self._auto_follow = false
    self._pending_cursor = vim.api.nvim_win_get_cursor(self._win)
end

---@param extmark_id integer?
function History:_scroll_to_agent_response(extmark_id)
    if not self._win or not vim.api.nvim_win_is_valid(self._win) then
        return
    end
    if not extmark_id then
        return
    end

    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, extmark_id, {})
    if not pos or #pos == 0 then
        return
    end

    self:_jump_to_row(pos[1])
end

--- Scroll the history window to the first agent response in the current user turn.
function History:scroll_to_first_agent_response()
    self:_scroll_to_agent_response(self._current_turn_first_agent_response_extmark_id)
end

--- Scroll the history window to the last agent response in the current user turn.
function History:scroll_to_last_agent_response()
    self:_scroll_to_agent_response(self._current_turn_last_agent_response_extmark_id)
end

--- Rows (0-indexed) of every live turn anchor, ascending.
---
--- Anchors are extmarks on the user label rows, so they follow every buffer
--- edit instead of being tracked as row numbers. Ids that no longer resolve (a
--- wiped buffer, an anchor namespace clear) are dropped here rather than
--- skipped forever.
---@return integer[]
function History:_live_turn_rows()
    local rows = {}
    local kept = {}
    if self._buf and vim.api.nvim_buf_is_valid(self._buf) then
        for _, id in ipairs(self._turn_anchors) do
            local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, turn_ns, id, {})
            if pos and #pos > 0 then
                rows[#rows + 1] = pos[1]
                kept[#kept + 1] = id
            end
        end
        if #kept ~= #self._turn_anchors then
            self._turn_anchors = kept
        end
        -- Render order is append order; sorting keeps navigation sane even if a
        -- replayed session ever lands out of order.
        table.sort(rows)
    end
    return rows
end

--- Resolve a turn motion against the anchor rows.
---
--- Pure (no buffer, no window) so the motion can be unit-tested directly.
--- `next` / `prev` move strictly past the cursor — no "jump to the start of my
--- own turn first" special case — so repeated presses always make progress. A
--- count that runs past the end of the list clamps to the last reachable turn;
--- only a motion with nothing ahead returns nil.
---@param rows integer[] ascending 0-indexed turn-start rows
---@param cursor_row integer 0-indexed cursor row
---@param direction "next"|"prev"
---@param count integer
---@return integer? index index into `rows`, nil when there is no target in that direction
function History.turn_target_index(rows, cursor_row, direction, count)
    count = math.max(1, count or 1)
    if direction == "prev" then
        local found
        for i = #rows, 1, -1 do
            if rows[i] < cursor_row then
                found = i
                break
            end
        end
        if not found then
            return nil
        end
        return math.max(1, found - (count - 1))
    end
    local found
    for i = 1, #rows do
        if rows[i] > cursor_row then
            found = i
            break
        end
    end
    if not found then
        return nil
    end
    return math.min(#rows, found + (count - 1))
end

--- Jump the history window to the next or previous turn.
---
--- A turn starts at its user message label: `next` lands on the following
--- turn's label, `prev` on the one above the cursor. Running past the last turn
--- lands at the buffer bottom and re-attaches the stream (the same place `G`
--- leaves you), so `]]` from anywhere reaches the live output.
---@param direction "next"|"prev"
---@param count? integer turns to move (default 1)
---@return boolean moved whether the cursor was moved
function History:goto_turn(direction, count)
    if not self._win or not vim.api.nvim_win_is_valid(self._win) then
        return false
    end
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return false
    end
    local rows = self:_live_turn_rows()
    if #rows == 0 then
        -- Nothing rendered yet (or the anchors are gone): there is no turn to
        -- navigate, and claiming a move would be a lie to callers.
        return false
    end
    local cursor_row = vim.api.nvim_win_get_cursor(self._win)[1] - 1
    local index = History.turn_target_index(rows, cursor_row, direction, count or 1)
    if not index then
        if direction ~= "next" then
            return false
        end
        -- Past the last turn: nothing left to land on, so go to the live end
        -- and follow it again — the reading session is over.
        self:_scroll_to_bottom()
        return true
    end
    self:_jump_to_row(rows[index])
    return true
end

function History:_pick_spinner()
    local opt = Config.options.spinner
    ---@type pi.SpinnerDef
    local s
    if type(opt) == "table" then
        s = { refresh_rate = opt.refresh_rate or 80, frames = opt.frames or opt }
    else
        s = spinner[opt] or spinner.robot
    end
    self._spinner_frames = s.frames
    self._spinner_rate = s.refresh_rate
end

--- Whether assistant messages render in the grouped (quiet) layout. Read at
--- call time: the option may change between turns.
---@return boolean
function History:_grouped()
    return Config.options.assistant_render ~= "classic"
end

-- Display width of a pending-row preview. A hard cap in DISPLAY COLUMNS, not
-- bytes: cutting at a byte offset splits a multi-byte character and the buffer
-- then shows mojibake (`<e8><ae>…`) for the rest of the session. `Text.thinking_head`
-- walks whole UTF-8 characters, so a CJK preview stays readable.
local PENDING_PREVIEW_WIDTH = 80

--- Rebuild the pending-queue preview as REAL buffer lines at the buffer end.
--- Unlike the old virt_lines rendering, real lines can hold the cursor, so a
--- queued message can be targeted with `dd`. The cost is re-anchoring: every
--- content append strips the block first (see _with_pending_stripped) and
--- this function re-appends it after, so content never lands below the block.
function History:_update_status_extmark()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    local empty = #self._pending_queue == 0 and not self._vision_pending
    -- Hot path: nothing to render and no stale block to strip.
    if empty and not self._pending_block_extmark then
        return
    end
    self:_with_modifiable(function()
        self:_strip_pending_block()
        if empty then
            return
        end

        -- Build the status rows.
        -- hls entries are { start_col, end_col, hl_group } in 0-indexed byte offsets.
        ---@type { text: string, hls: table[] }[]
        local rows = {}

        -- Vision fallback in progress: the latest submission is being rewritten
        -- (images described by the configured vision model).
        if self._vision_pending then
            local label = sanitize_line(Config.options.labels.vision_pending) .. " "
            local preview = sanitize_line(self._vision_pending.text)
            if preview == "" and self._vision_pending.image_count and self._vision_pending.image_count > 0 then
                preview = format_attachment_info(self._vision_pending.image_count)
            end
            preview = Text.thinking_head(preview, PENDING_PREVIEW_WIDTH)
            local suffix = " → " .. sanitize_line(self._vision_pending.model) .. "…"
            local prefix = "  " .. label
            local line = prefix .. preview .. suffix
            rows[#rows + 1] = {
                text = line,
                hls = {
                    { 2, #prefix, "PiPendingQueueLabel" },
                    { #prefix, #prefix + #preview, "PiPendingQueueText" },
                    { #prefix + #preview, #line, "PiPendingQueueLabel" },
                },
            }
        end

        -- Pending queue rows (left-aligned with a 2-space indent)
        for _, entry in ipairs(self._pending_queue) do
            local label = entry.queue_type == "steer" and (sanitize_line(Config.options.labels.steer_message) .. " ")
                or (sanitize_line(Config.options.labels.follow_up_message) .. " ")
            local preview = sanitize_line(entry.text)
            if preview == "" and entry.image_count and entry.image_count > 0 then
                preview = format_attachment_info(entry.image_count)
            end
            preview = Text.thinking_head(preview, PENDING_PREVIEW_WIDTH)
            local prefix = "  " .. label
            local text = prefix .. preview
            rows[#rows + 1] = {
                text = text,
                hls = { { 2, #prefix, "PiPendingQueueLabel" }, { #prefix, #text, "PiPendingQueueText" } },
            }
        end

        -- Append a blank margin line + one real line per row.
        local start = vim.api.nvim_buf_line_count(self._buf)
        local lines = { "" }
        for _, r in ipairs(rows) do
            lines[#lines + 1] = r.text
        end
        vim.api.nvim_buf_set_lines(self._buf, start, start, false, lines)
        -- right_gravity defaults to true: a line inserted AT the anchor row
        -- (tool output landing directly above the block) pushes the anchor
        -- down instead of leaving it on the new line — otherwise the next
        -- strip would delete the freshly written content.
        local ok, id = pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, start, 0, {})
        if ok then
            self._pending_block_extmark = id
        end
        -- Row highlights (skip the blank margin at `start`).
        for i, r in ipairs(rows) do
            local row = start + i
            for _, h in ipairs(r.hls) do
                pcall(vim.api.nvim_buf_add_highlight, self._buf, ns, h[3], row, h[1], h[2])
            end
        end
    end)
end

--- Delete the real-line pending block from the buffer end, if present.
--- Must run inside a `_with_modifiable` context.
function History:_strip_pending_block()
    if not self._pending_block_extmark then
        return
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, self._pending_block_extmark, {})
    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, self._pending_block_extmark)
    self._pending_block_extmark = nil
    if pos and pos[1] then
        local last = vim.api.nvim_buf_line_count(self._buf) - 1
        if pos[1] <= last then
            vim.api.nvim_buf_set_lines(self._buf, pos[1], -1, false, {})
        end
    end
end

--- Strip the pending block, run `fn` (a buffer write), then re-anchor the
--- block at the new buffer end so content never lands below it.
---@param fn fun()
function History:_with_pending_stripped(fn)
    self:_with_modifiable(function()
        self:_strip_pending_block()
        fn()
    end)
    self:_update_status_extmark()
end

--- True only while this caption is still the last content row. A caption that
--- any later content has pushed away no longer tightens anything, so the hint
--- cannot leak and needs no explicit clearing.
---@return boolean
function History:_caption_ends_content()
    local c = self._caption
    if type(c) ~= "table" or type(c.id) ~= "number" then
        return false
    end
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, self._buf, ns, c.id, {})
    if not ok or type(pos) ~= "table" or not pos[1] then
        self._caption = nil
        return false
    end
    if pos[1] ~= self:_content_end_row() then
        return false
    end
    local text = vim.api.nvim_buf_get_lines(self._buf, pos[1], pos[1] + 1, false)[1] or ""
    return text == c.text
end

--- Row of the last content line, excluding the pending-queue block.
--- All structural renderers (tool/thinking/bash/agent start/end) must read
--- geometry through this instead of raw `nvim_buf_line_count() - 1`, which
--- would include the block's rows whenever the queue is non-empty.
---@return integer
function History:_content_end_row()
    if self._pending_block_extmark then
        local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, self._pending_block_extmark, {})
        if pos and pos[1] then
            return math.max(pos[1] - 1, 0)
        end
    end
    return vim.api.nvim_buf_line_count(self._buf) - 1
end

--- Open the assistant segment of a grouped-mode message that rendered no
--- label: registers the entry and the turn's response anchor at `row`, which
--- is the segment's first content row. A no-op unless a segment is pending
--- (only grouped mode sets that flag), so classic output is untouched.
---
--- The entry's anchor is LEFT-gravity on purpose. `row` is usually the buffer's
--- last row at this point — the trailing breathing blank the message's first
--- text delta grows into (`_render_stream_text` computes `landing` from the
--- pre-append line count) — and the streamed text is written into that same
--- row. With `right_gravity` the mark would be dragged to the END of the whole
--- message, so the message's own rows would fall inside the previous entry's
--- range: for a turn whose earlier assistant message was tool-only that previous
--- entry has no text, and `gy` on the message reported "nothing to copy".
---@param row integer 0-indexed candidate content row
function History:_open_agent_segment(row)
    if not self._pending_agent_segment then
        return
    end
    self._pending_agent_segment = false
    row = math.min(math.max(0, row), math.max(0, vim.api.nvim_buf_line_count(self._buf) - 1))
    self:_register_entry("assistant", row, nil, { left_gravity = true })
    local response_extmark_id = vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {})
    if not self._current_turn_first_agent_response_extmark_id then
        self._current_turn_first_agent_response_extmark_id = response_extmark_id
    end
    self._current_turn_last_agent_response_extmark_id = response_extmark_id
end

-- ---------------------------------------------------------------------------
-- Grouped render: runs of consecutive thinking/tool events
--
-- A run is one summary row plus an inner region. While `hidden`, the inner
-- region is a pinned one-line view (failed calls, edit/write diffstats);
-- `<Tab>` on the summary or a pinned row swaps in the original member blocks
-- (`expanded_inner_lines`/`_marks`), captured with extmark ids so every member
-- keeps a working structure. All of it is gated on `_grouped()` - the classic
-- layout never opens a run.
-- ---------------------------------------------------------------------------

--- Tools that never join a run: they render standalone, exactly as classic.
--- `edit`/`write` are always_expanded renderers but are run MEMBERS with a
--- pinned row, so they are deliberately absent here.
---@param tool_name string
---@return boolean
local function is_run_breaker(tool_name)
    return tool_name == "ask" or tool_name == "todo_write"
end

--- Format a run's wall time the way tool durations read: `320ms`, `1.2s`.
---@param ms number
---@return string? text nil for a zero/unknown/sub-millisecond duration
local function format_run_duration(ms)
    if not (type(ms) == "number" and ms >= 1 and math.floor(ms) >= 1) then
        return nil
    end
    if ms < 1000 then
        return string.format("%dms", math.floor(ms))
    end
    local text = string.format("%.1fs", ms / 1000)
    return (text:gsub("%.0s$", "s"))
end

--- Wall-clock epoch milliseconds, with sub-second precision when libuv offers
--- it (the session's persisted timestamps are epoch ms).
---@return number
local function wall_epoch_ms()
    local uv = vim.uv
    local gettimeofday = uv and uv.gettimeofday
    if type(gettimeofday) == "function" then
        local ok, sec, usec = pcall(gettimeofday)
        if ok and type(sec) == "table" then
            local tv = sec
            if type(tv.sec) == "number" then
                return tv.sec * 1000 + math.floor((tv.usec or 0) / 1000)
            end
        elseif ok and type(sec) == "number" then
            return sec * 1000 + math.floor((type(usec) == "number" and usec or 0) / 1000)
        end
    end
    return os.time() * 1000
end

--- Build one live-activity entry for an executing tool call. The live
--- `on_tool_start` path and `revive_inflight_run` share this so their
--- display names/details cannot drift apart.
---@param tool_name string
---@param tool_input? table
---@param seq? integer
---@param base? string workspace base for path relativization in the detail
---@return pi.HistoryRunActiveTool
local function make_active_tool(tool_name, tool_input, seq, base)
    return {
        name = tool_name,
        display_name = Tools.flatten_line(Tools.tool_display_name(tool_name, tool_input)),
        detail = Tools.tool_row_detail(tool_name, tool_input, base),
        seq = seq or 0,
    }
end

--- Live elapsed wall time of an open run, from its own monotonic start.
---
--- `run.elapsed_ms` is only refreshed when a member ends, so it freezes while a
--- long call runs; the animated tail needs the value as of this tick. Replay
--- runs have no hrtime start and fall back to the recorded span.
---@param run pi.HistoryRun
---@return number ms
local function run_live_elapsed_ms(run)
    if type(run.t0) ~= "number" then
        return run.elapsed_ms or 0
    end
    -- Floor at 1ms: the live clock names a real duration from the first paint
    -- (format_run_duration omits 0ms), independent of how fast the first
    -- event landed.
    return math.max(1, (vim.uv.hrtime() / 1e9 - run.t0) * 1000)
end

---@param self pi.ChatHistory
---@param run pi.HistoryRun
---@param row integer
local function set_single_line_extmark(self, run, row)
    row = math.min(math.max(0, row), math.max(0, vim.api.nvim_buf_line_count(self._buf) - 1))
    -- Gravity right: a member block that rewrites its rows in place (delete +
    -- insert at the run's footer row) must carry the footer to the new bottom of
    -- the region, not leave it stranded at the insertion point.
    if run.end_extmark then
        local ok = pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, row, 0, { id = run.end_extmark })
        if ok then
            return
        end
    end
    run.end_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {})
end

--- Row of the run's summary line, or nil when the run is gone.
---@param run pi.HistoryRun
---@return integer?
function History:_run_summary_row(run)
    if not run.summary_extmark then
        return nil
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, run.summary_extmark, {})
    return pos and pos[1] or nil
end

--- Bounded last inner row of a visible (expanded) run.
---
--- A sealed run uses its right-gravity end anchor: inserts/deletes inside the
--- member blocks move the anchor, while trailing content after the run stays
--- outside. An open run can still append new member rows at the buffer end,
--- so its region reaches the content end (the run is always the tail content
--- while open).
---@param run pi.HistoryRun
---@return integer? row inclusive last inner row
function History:_run_visible_end_row(run)
    local summary_row = self:_run_summary_row(run)
    if not summary_row then
        return nil
    end
    if not run.sealed and self._run == run then
        return math.max(summary_row, self:_content_end_row())
    end
    if run.end_extmark then
        local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, run.end_extmark, {})
        local row = pos and pos[1] or nil
        if row then
            row = math.max(row, summary_row)
            return math.min(row, math.max(0, vim.api.nvim_buf_line_count(self._buf) - 1))
        end
    end
    local count = #(run.expanded_inner_lines or {})
    if count > 0 then
        return summary_row + count
    end
    return summary_row
end

--- Row of the run's last inner row (the summary row when the inner is empty).
---
--- While collapsed this is derived from the pinned rows we wrote, so trailing
--- content never extends the range. While expanded it is the bounded visible
--- end row tracked by the run's end anchor.
---@param run pi.HistoryRun
---@return integer? row
function History:_run_end_row(run)
    local summary_row = self:_run_summary_row(run)
    if not summary_row then
        return nil
    end
    if run.hidden then
        local count = #(run.collapsed_inner_lines or {})
        if count > 0 then
            return summary_row + count
        end
        return summary_row
    end
    return self:_run_visible_end_row(run) or summary_row
end

--- Whether `run` is the open run of a live turn: the only summary row that
--- animates. Grouped mode only; a replayed (resumed/historical) run must never
--- animate, and an aborted run is already frozen for deterministic output.
---@param run pi.HistoryRun
---@return boolean
function History:_run_is_live(run)
    return self:_grouped() and not run.sealed and not run.replay and not run.aborted and self._run == run
end

--- Text of the run summary row.
--- @param run pi.HistoryRun
--- @return string
function History:_run_summary_text(run)
    local fold = run.expanded and Tools.GLYPHS.FOLD_OPEN or Tools.GLYPHS.FOLD_CLOSE
    local parts = {} ---@type string[]
    local breakdown = Tools.run_breakdown(run.tool_names)
    if breakdown ~= "" then
        parts[#parts + 1] = breakdown
    end
    if run.thoughts > 0 then
        parts[#parts + 1] = run.thoughts .. (run.thoughts == 1 and " thought" or " thoughts")
    end
    if #parts == 0 then
        parts[#parts + 1] = run.steps .. (run.steps == 1 and " step" or " steps")
    end
    -- A live run leaves the duration to the animated tail (`_run_sync_live`),
    -- which ticks it. The sealed row keeps it here, where it has always been.
    -- An aborted run takes the duration's slot instead: `aborted`, no duration.
    if run.aborted then
        parts[#parts + 1] = "aborted"
    elseif not self:_run_is_live(run) then
        local duration = format_run_duration(run.elapsed_ms)
        if duration then
            parts[#parts + 1] = duration
        end
    end
    if run.failed > 0 then
        parts[#parts + 1] = run.failed .. " failed"
    end
    return sanitize_line(fold .. table.concat(parts, " · "))
end

--- Rewrite the summary row (text + highlights) from the run's current stats.
---@param run pi.HistoryRun
function History:_run_render_summary(run)
    local row = self:_run_summary_row(run)
    if not row then
        return
    end
    local text = self:_run_summary_text(run)
    local cur = vim.api.nvim_buf_get_lines(self._buf, row, row + 1, false)[1] or ""
    if cur == text and #(run.summary_hl or {}) >= 2 then
        -- Same text and the two highlight spans are still attached: the common
        -- per-event case (stats unchanged) skips the del+set churn entirely. A
        -- fold toggle changes the text, so it never lands here.
        self:_run_sync_live(run)
        return
    end
    if cur ~= text then
        -- set_text, not set_lines: replacing the row would move the summary
        -- extmark (gravity right follows the inserted line) and every later
        -- re-render would then land one row lower.
        self:_with_modifiable(function()
            vim.api.nvim_buf_set_text(self._buf, row, 0, row, #cur, { text })
        end)
    end
    local fold = run.expanded and Tools.GLYPHS.FOLD_OPEN or Tools.GLYPHS.FOLD_CLOSE
    run.summary_hl = run.summary_hl or {}
    local ranges = {
        { 0, #fold, "PiToolBorder" },
        { #fold, #text, "PiToolHeader" },
    }
    for i, range in ipairs(ranges) do
        local ok, id = pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, row, range[1], {
            id = run.summary_hl[i],
            end_col = range[2],
            hl_group = range[3],
        })
        if ok then
            run.summary_hl[i] = id
        end
    end
    self:_run_sync_live(run)
end

--- Display rows the live activity row may use: the thinking row, when present,
--- always takes one of them, so at most `LIVE_ACTIVITY_ROWS - 1` executing
--- calls show; further parallel calls collapse into ` (+N)` (thinking not
--- counted) on the last displayed tool row.
local LIVE_ACTIVITY_ROWS = 3

--- Chunks of the live activity row of an open run: one line per executing call
--- (oldest first, with the tool's own icon and the same display name/detail its
--- block header shows), then the streaming thought with a rolling tail of its
--- text, or `working…` while the run waits for the model. The spinner lives on
--- the summary row above, so each activity row starts with its own icon.
---
--- Buffer-free: it runs on an animation tick, so it reads nothing beyond the run
--- itself and the thinking accumulator (and that only for the rolling tail).
---@param run pi.HistoryRun
---@return { [1]: string, [2]: string }[][] virt_lines chunk lists
function History:_run_live_virt_lines(run)
    local indent = Tools.GLYPHS.INDENT
    local width = math.max(12, self:_history_width() - 1)
    local activity = Tools.run_live_activity(run.active_thinking, run.active_tools)
    if run.active_thinking and self._thinking_accum then
        -- The newest lines of the streaming thought, flattened: a rolling tail
        -- of what the model is saying right now beats the first words.
        local lines = self._thinking_accum.lines or {}
        local tail = {}
        for i = math.max(1, #lines - 2), #lines do
            tail[#tail + 1] = lines[i]
        end
        local preview = sanitize_line(Text.thinking_flat(tail))
        for _, act in ipairs(activity) do
            if act.kind == "thinking" then
                act.preview = preview
            end
        end
    end
    local duration = format_run_duration(run_live_elapsed_ms(run))
    local out = {}
    local function new_line()
        local chunks = { { indent, "PiToolStatus" } }
        return chunks, vim.fn.strdisplaywidth(indent)
    end
    --- Append `text` when it fits the window; an over-cap tool detail elides
    --- its middle (`Tools.truncate_line`, tail-heavy), while streaming thought
    --- keeps only its TAIL (`tail_mode`, `Text.thinking_tail`).
    local function add(chunks, used, text, hl, tail_mode)
        if type(text) ~= "string" or text == "" then
            return used
        end
        text = sanitize_line(text)
        if text == "" then
            return used
        end
        local room = width - used
        if room <= 1 then
            return used
        end
        if vim.fn.strdisplaywidth(text) > room then
            text = tail_mode and Text.thinking_tail(text, room) or Tools.truncate_line(text, room)
        end
        chunks[#chunks + 1] = { text, hl }
        return used + vim.fn.strdisplaywidth(text)
    end
    if #activity == 0 then
        local chunks, used = new_line()
        used = add(chunks, used, "working…", "PiToolStatus")
        add(chunks, used, duration and (" · " .. duration) or "", "PiToolStatus")
        return { chunks }
    end
    -- Tools come first, thinking last (`Tools.run_live_activity`). Thinking
    -- always shows (one row), so tools get the remaining budget; overflow
    -- counts tools only and rides on the last displayed tool row.
    local has_thinking = #activity > 0 and activity[#activity].kind == "thinking"
    local tool_count = has_thinking and #activity - 1 or #activity
    local tool_limit = math.min(tool_count, has_thinking and LIVE_ACTIVITY_ROWS - 1 or LIVE_ACTIVITY_ROWS)
    local hidden_tools = tool_count - tool_limit
    local limit = tool_limit + (has_thinking and 1 or 0)
    for i = 1, limit do
        local act = (has_thinking and i > tool_limit) and activity[#activity] or activity[i]
        local chunks, used = new_line()
        if act.kind == "thinking" then
            used = add(chunks, used, (act.icon or "") .. " ", "PiThinking")
            if act.preview and act.preview ~= "" then
                used = add(chunks, used, act.preview, "PiThinkingPreview", true)
            else
                used = add(chunks, used, "thinking…", "PiThinkingPreview")
            end
        else
            used = add(chunks, used, (act.icon or "") .. " ", "PiToolHeader")
            used = add(chunks, used, act.name or "", "PiToolHeader")
            if act.detail and act.detail ~= "" then
                used = add(chunks, used, "  ", "PiToolStatus")
                used = add(chunks, used, act.detail, "PiToolCall")
            end
        end
        if hidden_tools > 0 and i == tool_limit then
            used = add(chunks, used, " (+" .. hidden_tools .. ")", "PiToolStatus")
        end
        if i == 1 then
            add(chunks, used, duration and (" · " .. duration) or "", "PiToolStatus")
        end
        out[#out + 1] = chunks
    end
    return out
end

--- Draw (or remove) the live animation of an open run: the inline spinner frame
--- after the summary row's fold glyph and the `virt_lines` activity rows below
--- it.
---
--- Both are extmarks, re-set on every spinner tick: a tick never rewrites or
--- inserts buffer text, so a streaming turn's pinned/expanded view stays
--- byte-identical (the collapsed view takes no live update), copy keeps
--- returning source text, the cursor is never displaced, and 12 frames a second
--- cost no undo entry, no `changedtick` bump and no `modifiable` toggle. The
--- summary row's own text is rebuilt by `_run_render_summary` on structural
--- events only.
---
--- Idempotent: it re-anchors the marks (a summary rewrite moves every mark on
--- the row) and skips the activity write when the rendered text did not change.
---@param run pi.HistoryRun
function History:_run_sync_live(run)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    local function drop()
        if run.live_lines then
            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, run.live_lines)
            run.live_lines = nil
        end
        if run.summary_spin then
            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, run.summary_spin)
            run.summary_spin = nil
        end
        run.live_key = nil
    end
    local row = self:_run_summary_row(run)
    if not row or not self:_run_is_live(run) then
        drop()
        return
    end
    -- The status glyph lives after the fold glyph: `▸ <frame> <stats>` while
    -- live. Inline virtual text keeps the buffer text (`▸ <stats>`) canonical
    -- and lets the frame change without touching the buffer.
    local fold = run.expanded and Tools.GLYPHS.FOLD_OPEN or Tools.GLYPHS.FOLD_CLOSE
    local frame = (self._spinner_frames or {})[self._spinner_index] or ""
    local ok_spin, spin_id = pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, row, #fold, {
        id = run.summary_spin,
        virt_text = { { frame .. " ", "PiToolRunning" } },
        virt_text_pos = "inline",
    })
    if ok_spin then
        run.summary_spin = spin_id
    end
    local virt_lines = self:_run_live_virt_lines(run)
    local texts = {}
    for _, chunks in ipairs(virt_lines) do
        local parts = {}
        for _, chunk in ipairs(chunks) do
            parts[#parts + 1] = chunk[1]
        end
        texts[#texts + 1] = table.concat(parts)
    end
    local key = table.concat(texts, "\n")
    if run.live_lines and key == run.live_key then
        return
    end
    local ok, id = pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, row, 0, {
        id = run.live_lines,
        virt_lines = virt_lines,
        virt_lines_above = false,
        priority = 60,
    })
    if ok then
        run.live_lines = id
        run.live_key = key
    end
end

local PINNED_MIN_BUDGET = 20
local FAILURE_SEPARATOR = " — "
local FAILURE_MIN_DETAIL = 16
local FAILURE_DETAIL_SHARE = 0.30
local FAILURE_REASON_MAX = 120

--- Build one pinned failure row inside `budget` display columns.
---@param name string
---@param member pi.HistoryRunMember
---@param cwd? string
---@param labels table
---@param budget integer
---@return string line
---@return { col: integer, end_col: integer, hl_group: string }[] spans
local function build_pinned_failure_row(name, member, cwd, labels, budget)
    local indent = Tools.GLYPHS.INDENT
    local glyph = sanitize_line(labels.tool_failure)
    local icon = sanitize_line(Tools.get_tool_icon(name))
    local name_out = sanitize_line(name)
    local detail = Tools.flatten_line(Tools.tool_row_detail(name, member.input, cwd) or "")
    local raw_reason = Tools.tool_error_line(name, member.result, true, member.input)
    local reason = ""
    if raw_reason ~= nil then
        reason = Tools.strip_failure_mark(raw_reason, labels.tool_failure)
    end
    if reason == "" then
        reason = sanitize_line(Tools.resolve_status(member.result, true))
    end
    reason = sanitize_line(reason)

    local sep_w = vim.fn.strdisplaywidth(FAILURE_SEPARATOR)
    local overhead = indent .. glyph .. " " .. icon .. " "
    local prefix = overhead .. name_out
    local available = budget - vim.fn.strdisplaywidth(prefix) - sep_w
    if available < 1 then
        local allowed_name = budget - sep_w - 1 - vim.fn.strdisplaywidth(overhead)
        if allowed_name >= 1 then
            name_out = Tools.truncate_line(name_out, allowed_name)
        else
            name_out = ""
        end
        prefix = overhead .. name_out
        available = budget - vim.fn.strdisplaywidth(prefix) - sep_w
    end
    local pathological = available < 1

    local dw = vim.fn.strdisplaywidth(detail)
    local rw = math.min(vim.fn.strdisplaywidth(reason), FAILURE_REASON_MAX)
    local keep_detail = false
    local detail_budget = 0
    local reason_budget = available
    local detail_gap = 2
    local avail = available - detail_gap
    if detail == "" then
        keep_detail = false
        reason_budget = available
    elseif dw + rw <= avail then
        keep_detail = true
        detail_budget = dw
        reason_budget = rw
    elseif rw + FAILURE_MIN_DETAIL <= avail then
        keep_detail = true
        reason_budget = rw
        detail_budget = math.min(dw, avail - rw)
    else
        local dshare = math.min(dw, math.floor(avail * FAILURE_DETAIL_SHARE))
        if dshare < FAILURE_MIN_DETAIL then
            keep_detail = false
            reason_budget = available
        else
            keep_detail = true
            detail_budget = dshare
            reason_budget = avail - dshare
        end
    end
    if pathological then
        keep_detail = false
        reason_budget = available
    end

    local detail_out = ""
    if keep_detail then
        detail_out = Tools.truncate_line(detail, math.max(1, detail_budget))
        if detail_out == "" then
            keep_detail = false
        end
    end
    local reason_target = math.max(1, math.min(FAILURE_REASON_MAX, reason_budget))
    local reason_out = Tools.truncate_line(reason, reason_target)
    local line
    if keep_detail then
        line = prefix .. "  " .. detail_out .. FAILURE_SEPARATOR .. reason_out
    else
        line = prefix .. FAILURE_SEPARATOR .. reason_out
    end

    local spans = {} ---@type { col: integer, end_col: integer, hl_group: string }[]
    local function add_span(col, end_col, hl_group)
        col = math.max(0, math.min(col, #line))
        end_col = math.max(0, math.min(end_col, #line))
        if end_col > col then
            spans[#spans + 1] = { col = col, end_col = end_col, hl_group = hl_group }
        end
    end

    if vim.fn.strdisplaywidth(line) > budget then
        -- Pathological prefix: middle-elide the whole row and keep only safe spans.
        line = Tools.truncate_line(line, budget)
        local glyph_end = #indent + #glyph
        if #line >= glyph_end and line:sub(#indent + 1, glyph_end) == glyph then
            add_span(#indent, glyph_end, "PiToolError")
            if #line > glyph_end then
                add_span(glyph_end, #line, "PiToolCall")
            end
        elseif #line > 0 then
            add_span(0, #line, "PiToolCall")
        end
        return line, spans
    end

    local pos = #indent
    add_span(pos, pos + #glyph, "PiToolError")
    pos = pos + #glyph + 1
    local header_start = pos
    local header_end = header_start + #icon + 1 + #name_out
    add_span(header_start, header_end, "PiToolHeader")
    pos = header_end
    if keep_detail then
        add_span(pos, pos + 2, "PiToolStatus")
        pos = pos + 2
        add_span(pos, pos + #detail_out, "PiToolCall")
        pos = pos + #detail_out
    end
    add_span(pos, pos + #FAILURE_SEPARATOR, "PiToolStatus")
    pos = pos + #FAILURE_SEPARATOR
    add_span(pos, pos + #reason_out, "PiToolCall")
    return line, spans
end

--- The pinned (collapsed) view of a run: one row per failed call, then the
--- per-file edit/write ledger, then a trailing blank row.
---@param run pi.HistoryRun
---@return string[] lines 0-indexed rows relative to the first inner row
---@return { row: integer, col: integer, end_col: integer, hl_group: string }[] marks
---@return table<integer, string> paths 0-based inner row offset -> absolute path (file rows only)
function History:_run_build_pinned(run)
    self:_ensure_realign_autocmd()
    local labels = Config.options.labels
    local indent = Tools.GLYPHS.INDENT
    local width = self:_history_width()
    run.pinned_width = width
    local budget = math.max(PINNED_MIN_BUDGET, width - 1)
    local lines, marks, paths = {}, {}, {}
    -- Failure rows first: one per failing call, in member order, never capped.
    for _, member in ipairs(run.members) do
        local name = member.name or ""
        if member.type == "tool" and name ~= "" and member.is_error then
            local line, spans = build_pinned_failure_row(name, member, self._cwd, labels, budget)
            lines[#lines + 1] = line
            local row = #lines - 1
            for _, span in ipairs(spans) do
                marks[#marks + 1] = {
                    row = row,
                    col = span.col,
                    end_col = span.end_col,
                    hl_group = span.hl_group,
                }
            end
        end
    end
    -- Per-file ledger: one row per distinct file changed by the run.
    local files = Tools.group_edits(run.members, self._cwd)
    local display_paths = {}
    for i, file in ipairs(files) do
        display_paths[i] = Path.display(file.path, { base = self._cwd })
    end
    local prefix = #files >= 2 and Tools.common_dir_prefix(display_paths) or ""
    if prefix ~= "" then
        local folder = sanitize_line(Tools.GLYPHS.FOLDER)
        local header_prefix = sanitize_line(indent .. folder)
        local prefix_out = sanitize_line(prefix)
        local line = header_prefix .. prefix_out
        if vim.fn.strdisplaywidth(line) > budget then
            local avail = budget - vim.fn.strdisplaywidth(header_prefix)
            if avail >= 2 then
                local body = prefix_out
                local trailing = ""
                if body:sub(-1) == "/" then
                    trailing = "/"
                    body = body:sub(1, -2)
                end
                local body_out = Tools.truncate_line(body, avail - 1)
                line = header_prefix .. body_out .. trailing
            else
                line = header_prefix .. Tools.truncate_line(prefix_out, math.max(1, avail))
            end
            if vim.fn.strdisplaywidth(line) > budget then
                line = Tools.truncate_line(line, budget)
            end
        end
        lines[#lines + 1] = line
        marks[#marks + 1] = { row = #lines - 1, col = 0, end_col = #line, hl_group = "PiToolStatus" }
    end
    local max = tonumber(Config.options.assistant_files_max) or 10
    max = math.floor(max)
    if max < 0 then
        max = 10
    end
    local file_indent = prefix ~= "" and (indent .. "  ") or indent
    local limit = max > 0 and math.min(#files, max) or #files
    for i = 1, limit do
        local file = files[i]
        local display = display_paths[i]
        local verbs = Tools.run_breakdown(file.verbs)
        local icon = Tools.get_tool_icon(file.verbs[#file.verbs])
        local tail = prefix ~= "" and display:sub(#prefix + 1) or display
        local stat = Tools.edit_stat(file.added, file.removed, file.edits)
        local head = sanitize_line(file_indent .. icon .. " " .. verbs)
        local tail_out = sanitize_line(tail)
        local line = head .. "  " .. tail_out .. "  " .. stat
        if vim.fn.strdisplaywidth(line) > budget then
            local available_path = budget - vim.fn.strdisplaywidth(head) - 4 - vim.fn.strdisplaywidth(stat)
            if available_path >= 1 then
                local path_out = Tools.truncate_line(tail_out, available_path)
                line = head .. "  " .. path_out .. "  " .. stat
            else
                local short = head .. "  " .. stat
                if vim.fn.strdisplaywidth(short) <= budget then
                    line = short
                else
                    line = Tools.truncate_line(line, budget)
                end
            end
            if vim.fn.strdisplaywidth(line) > budget then
                line = Tools.truncate_line(line, budget)
            end
        end
        lines[#lines + 1] = line
        paths[#lines - 1] = file.path
        local row = #lines - 1
        local header_end = math.min(#head, #line)
        if header_end > #file_indent then
            marks[#marks + 1] = {
                row = row,
                col = #file_indent,
                end_col = header_end,
                hl_group = "PiToolHeader",
            }
        end
        local call_start = math.min(#head, #line)
        if #line > call_start then
            marks[#marks + 1] = {
                row = row,
                col = call_start,
                end_col = #line,
                hl_group = "PiToolCall",
            }
        end
    end
    if max > 0 and #files > max then
        local line = sanitize_line(indent .. "⋯ +" .. (#files - max) .. " more files")
        if vim.fn.strdisplaywidth(line) > budget then
            line = Tools.truncate_line(line, budget)
        end
        lines[#lines + 1] = line
        if #line > 0 then
            marks[#marks + 1] = { row = #lines - 1, col = 0, end_col = #line, hl_group = "PiToolStatus" }
        end
    end
    lines[#lines + 1] = ""
    return lines, marks, paths
end

--- Open (or return) the run that is currently collecting members. Appends the
--- summary row after exactly one blank line.
---@param opts? { replay?: boolean }
---@return pi.HistoryRun
function History:_run_open(opts)
    self:_drop_prose_tail()
    -- A (new or already open) run supersedes any backfill target: a
    -- trailing thinking block must never count into a run sealed before
    -- this run opened.
    self._last_sealed_run = nil
    local open = self._run
    if open and not open.sealed then
        -- A further member joins: the run is no longer empty-thinking-only,
        -- so it must survive the seal.
        open.empty_thinking_only = nil
        return open
    end
    local replay = opts ~= nil and opts.replay == true
    local t0
    if not replay then
        t0 = vim.uv.hrtime() / 1e9
    end
    local expanded_startup = self._blocks_expanded
    ---@type pi.HistoryRun
    local run = {
        summary_hl = {},
        steps = 0,
        tool_names = {},
        thoughts = 0,
        failed = 0,
        t0 = t0,
        replay = replay or nil,
        elapsed_ms = 0,
        members = {},
        expanded = expanded_startup,
        hidden = not expanded_startup,
        sealed = false,
        expanded_inner_lines = {},
        expanded_inner_marks = {},
        collapsed_inner_lines = {},
        active_tools = {},
    }
    -- Set before the summary text is built: an open live run's row omits the
    -- duration (the animated tail ticks it), and `_run_is_live` reads identity.
    self._run = run
    local tight = self:_caption_ends_content()
    local last_row = self:_content_end_row()
    local cur = vim.api.nvim_buf_get_lines(self._buf, last_row, last_row + 1, false)[1] or ""
    local summary_text = self:_run_summary_text(run)
    local lines = (cur == "" or tight) and { summary_text } or { "", summary_text }
    local start = self:_append_lines(lines)
    local row = lines[1] == "" and start + 1 or start
    run.summary_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {})
    self._runs[#self._runs + 1] = run
    self._last_was_inline = false
    self:_run_render_summary(run)
    -- Ensure the collapsed view starts with its pinned rows (at least the
    -- trailing blank), matching the geometry every later refresh builds on.
    if run.hidden then
        self:_run_refresh_pinned(run)
    end
    -- The summary row opens the label-less assistant segment of this message.
    self:_open_agent_segment(row)
    if not self._agent_text_start_row then
        self._agent_text_start_row = row
    end
    if not self._segment_start_row then
        self._segment_start_row = row
    end
    -- An open run animates its summary row even when no tool block and no
    -- status text hold the timer (pure thinking, or the model round-trip).
    self:_sync_spinner_timer()
    return run
end

--- Record replayed timing bounds (assistant message epoch ms) on a replay
--- run: keep the earliest start and latest end, derive the duration from them,
--- and refresh the summary row. Never touches hrtime.
---@param run pi.HistoryRun
---@param started_at? number epoch ms when the member's assistant message started
---@param ended_at? number epoch ms when the member's assistant message ended
function History:_run_note_replay_timing(run, started_at, ended_at)
    if type(started_at) == "number" then
        run.start_ms = math.min(run.start_ms or started_at, started_at)
    end
    if type(ended_at) == "number" then
        run.end_ms = math.max(run.end_ms or ended_at, ended_at)
    end
    if run.aborted then
        run.elapsed_ms = 0
    elseif run.start_ms and run.end_ms and run.end_ms > run.start_ms then
        run.elapsed_ms = run.end_ms - run.start_ms
    else
        run.elapsed_ms = 0
    end
    self:_run_render_summary(run)
end

--- Capture the run's full inner rows + marks and refresh the summary.
---
--- The captured range is bounded to the run's own inner rows: an open run is
--- still the tail content and reaches the content end, while a sealed run uses
--- its tracked end anchor so trailing content after the run is never swept
--- into the expanded snapshot. The run's own end/summary marks are excluded
--- from the saved marks (they are bookkeeping, not member structure).
---@param run pi.HistoryRun
---@param no_append? boolean capture the current rows without appending a trailing blank
---@return boolean captured
function History:_run_capture(run, no_append)
    local summary_row = self:_run_summary_row(run)
    if not summary_row then
        return false
    end
    local inner_start = summary_row + 1
    local end_row
    if not run.sealed and self._run == run then
        end_row = self:_content_end_row()
        local last_line
        if end_row >= inner_start and end_row < vim.api.nvim_buf_line_count(self._buf) then
            last_line = vim.api.nvim_buf_get_lines(self._buf, end_row, end_row + 1, false)[1] or ""
        end
        if not no_append and (not last_line or last_line ~= "") then
            -- Both inner views end with a trailing blank row (block footer rhythm).
            end_row = self:_append_lines({ "" })
        end
        if end_row < inner_start then
            end_row = inner_start
        end
    else
        end_row = self:_run_visible_end_row(run) or summary_row
    end
    local lines, marks = {}, {}
    if end_row >= inner_start then
        lines = vim.api.nvim_buf_get_lines(self._buf, inner_start, end_row + 1, false)
        local excluded = {}
        if run.end_extmark then
            excluded[run.end_extmark] = true
        end
        if run.summary_extmark then
            excluded[run.summary_extmark] = true
        end
        for _, id in ipairs(run.summary_hl or {}) do
            excluded[id] = true
        end
        for _, em in ipairs(capture_marks_with_ids(self._buf, ns, inner_start, end_row)) do
            if not excluded[em.id] then
                marks[#marks + 1] = em
            end
        end
    end
    run.expanded_inner_lines = lines
    run.expanded_inner_marks = marks
    run.has_snapshot = true
    set_single_line_extmark(self, run, end_row)
    run.hidden = false
    self:_run_render_summary(run)
    return true
end

--- Refresh a run's saved expanded snapshot when its members are visible.
--- No-op: the expanded view lives in the buffer, and collapse captures it
--- fresh. Capturing on every live update was O(run rows x marks) per event.
---@param run pi.HistoryRun?
function History:_run_refresh_expanded(run)
    if not run then
        return
    end
end

--- Refresh the saved expanded snapshot of a tool block's run after an in-run
--- mutation (live update, auto-collapse, or member <Tab> toggle).
---@param block pi.ToolBlock
function History:_refresh_tool_run_snapshot(block)
    if not block or not block.run then
        return
    end
    self:_run_refresh_expanded(block.run)
end

--- Discard a run outright: delete its summary and inner rows, drop every
--- extmark it owns, and forget the run itself. Used only for a run whose
--- sole member turned out to be an empty thinking block, so the turn
--- renders no run row at all. A no-op when the run is not the tail content
--- (its rows are gone from the buffer only when nothing sits after them
--- inside the content region).
---@param run pi.HistoryRun
---@param extra_extmark? integer one additional extmark to delete (the thinking preview)
function History:_run_discard(run, extra_extmark)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    local summary_row = self:_run_summary_row(run)
    if summary_row then
        local end_row = self:_run_end_row(run) or summary_row
        local content_end = self:_content_end_row()
        if end_row >= content_end then
            vim.api.nvim_buf_clear_namespace(self._buf, ns, summary_row, end_row + 1)
            self:_with_modifiable(function()
                vim.api.nvim_buf_set_lines(self._buf, summary_row, end_row + 1, false, {})
            end)
            -- Segment anchors that pointed into the deleted rows now dangle
            -- past the new tail; pull them back to the row above the run.
            local anchor_row = math.max(summary_row - 1, 0)
            if self._agent_text_start_row and self._agent_text_start_row > end_row then
                self._agent_text_start_row = anchor_row
            end
            if self._segment_start_row and self._segment_start_row > end_row then
                self._segment_start_row = anchor_row
            end
        end
    end
    local marks = { run.summary_extmark, run.end_extmark, run.live_lines, run.summary_spin, extra_extmark }
    for _, id in ipairs(run.summary_hl or {}) do
        marks[#marks + 1] = id
    end
    for _, id in ipairs(marks) do
        if id then
            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, id)
        end
    end
    run.summary_extmark = nil
    run.end_extmark = nil
    run.live_lines = nil
    run.summary_spin = nil
    run.live_key = nil
    run.summary_hl = {}
    for i = #self._runs, 1, -1 do
        if self._runs[i] == run then
            table.remove(self._runs, i)
        end
    end
    if self._run == run then
        self._run = nil
    end
    if self._last_sealed_run == run then
        self._last_sealed_run = nil
    end
    self:_sync_spinner_timer()
end

--- Replace the run's inner rows with the pinned view.
---@param run pi.HistoryRun
---@param skip_capture? boolean the caller already refreshed the expanded snapshot
function History:_run_hide(run, skip_capture)
    if run.hidden then
        return
    end
    local summary_row = self:_run_summary_row(run)
    if not summary_row then
        return
    end
    -- Snapshot the current visible expanded view first: member updates and
    -- member-block toggles that happened while the run was expanded must
    -- survive collapse -> re-expand. Callers that just captured the run
    -- (`_with_run`, `_run_seal`) skip this second, identical read.
    if not skip_capture then
        -- Snapshot the exact visible rows, without appending a synthetic
        -- trailing blank the buffer does not have.
        self:_run_capture(run, true)
    end
    local end_row = self:_run_end_row(run) or summary_row
    local inner_start = summary_row + 1
    local pinned, marks, paths = self:_run_build_pinned(run)
    vim.api.nvim_buf_clear_namespace(self._buf, ns, inner_start, end_row + 1)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, inner_start, end_row + 1, false, pinned)
        for _, m in ipairs(marks) do
            vim.api.nvim_buf_set_extmark(self._buf, ns, inner_start + m.row, m.col, {
                end_col = m.end_col,
                hl_group = m.hl_group,
            })
        end
    end)
    run.collapsed_inner_lines = pinned
    run.pinned_paths = paths
    set_single_line_extmark(self, run, inner_start + #pinned - 1)
    run.hidden = true
    run.expanded = false
    self:_run_render_summary(run)
    self._needs_breathing_line = true
end

--- Whether a run is currently collapsed and should defer member rendering.
---@param run pi.HistoryRun?
---@return boolean
function History:_run_defers_render(run)
    return self:_grouped() and run ~= nil and run.hidden and not run.expanded
end

--- Refresh the collapsed pinned rows after a member changed them (failure,
--- edit/write diffstat). Cheap when unchanged.
---@param run pi.HistoryRun
function History:_run_refresh_pinned(run)
    if not run.hidden or run.expanded then
        return
    end
    local summary_row = self:_run_summary_row(run)
    if not summary_row then
        return
    end
    local pinned, marks, paths = self:_run_build_pinned(run)
    run.pinned_paths = paths
    local old = run.collapsed_inner_lines or {}
    if #old == #pinned then
        local same = true
        for i = 1, #pinned do
            if old[i] ~= pinned[i] then
                same = false
                break
            end
        end
        if same then
            return
        end
    end
    local inner_start = summary_row + 1
    vim.api.nvim_buf_clear_namespace(self._buf, ns, inner_start, inner_start + #old)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, inner_start, inner_start + #old, false, pinned)
        for _, m in ipairs(marks) do
            vim.api.nvim_buf_set_extmark(self._buf, ns, inner_start + m.row, m.col, {
                end_col = m.end_col,
                hl_group = m.hl_group,
            })
        end
    end)
    run.collapsed_inner_lines = pinned
    set_single_line_extmark(self, run, inner_start + #pinned - 1)
    self:_maybe_scroll()
end

--- Re-render a run's members in an isolated classic History buffer (scratch),
--- returning the rendered rows and marks so a collapsed run is materialized
--- only when the user expands it.
---@param run pi.HistoryRun
---@param opts? { no_window?: boolean } render width-independent (copy source)
---@return { lines: string[], marks: table[], tool_blocks: table, thinking_blocks: table[] }
function History:_run_scratch_replay(run, opts)
    local saved_render = Config.options.assistant_render
    local saved_schedule = vim.schedule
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
    Config.options.assistant_render = "classic"
    scratch_seq = scratch_seq + 1
    local created, scratch = pcall(History.new, "grouped-scratch-" .. tostring(scratch_seq))
    local result = { lines = {}, marks = {}, tool_blocks = {}, thinking_blocks = {} }
    local ok_run, err = true, nil
    if created and scratch then
        if opts and opts.no_window then
            scratch._win = nil
        else
            scratch._win = self._win
        end
        scratch._cwd = self._cwd
        scratch._show_thinking = self._show_thinking
        scratch._blocks_expanded = self._blocks_expanded
        scratch._replaying = true
        scratch._grouped_member_replay = true
        ok_run, err = pcall(function()
            for _, member in ipairs(run.members) do
                if member.type == "thinking" then
                    scratch:on_thinking_start({ replay = true, unmeasured = true })
                    drain()
                    local thought = member.thinking
                    local text = thought and (thought.text or table.concat(thought.lines or {}, "\n")) or ""
                    if text ~= "" then
                        scratch:on_thinking_delta(text)
                        drain()
                    end
                    scratch:on_thinking_end()
                    drain()
                    if thought and thought.header and thought.header ~= "Thought" then
                        local block = scratch._thinking_blocks[#scratch._thinking_blocks]
                        if block and block.visible then
                            local pos = vim.api.nvim_buf_get_extmark_by_id(scratch._buf, ns, block.anchor, {})
                            local header_offset = block.leading_blank == false and 0 or 1
                            local header_row = pos and pos[1] and (pos[1] + header_offset) or nil
                            if header_row then
                                local label = sanitize_line(Config.options.labels.thinking)
                                local header_text = sanitize_line(label .. " " .. thought.header)
                                scratch:_with_modifiable(function()
                                    vim.api.nvim_buf_set_lines(
                                        scratch._buf,
                                        header_row,
                                        header_row + 1,
                                        false,
                                        { header_text }
                                    )
                                    vim.api.nvim_buf_set_extmark(scratch._buf, ns, header_row, 0, {
                                        end_col = #header_text,
                                        hl_group = "PiThinking",
                                    })
                                end)
                                block.header = thought.header
                            end
                        end
                    end
                elseif member.type == "tool" then
                    local id = member.id or ("run-member-" .. tostring(#result.tool_blocks))
                    scratch:on_tool_start(member.name, id, member.input, {
                        replay = true,
                        started_at = member.started_at,
                    })
                    drain()
                    if member.finished then
                        scratch:on_tool_end(member.name, id, member.result, member.is_error, {
                            replay = true,
                            started_at = member.started_at,
                            ended_at = member.ended_at,
                        })
                        drain()
                    end
                end
            end
        end)
        if ok_run then
            local last = vim.api.nvim_buf_line_count(scratch._buf) - 1
            result.lines = vim.api.nvim_buf_get_lines(scratch._buf, 0, last + 1, false)
            result.marks = capture_marks_with_ids(scratch._buf, ns, 0, last)
            for id, block in pairs(scratch._tool_blocks) do
                result.tool_blocks[id] = block
            end
            result.thinking_blocks = scratch._thinking_blocks
        end
        if scratch._spinner_timer then
            pcall(function()
                scratch._spinner_timer:stop()
            end)
        end
        pcall(vim.api.nvim_buf_delete, scratch._buf, { force = true })
    end
    vim.schedule = saved_schedule
    Config.options.assistant_render = saved_render
    if not created or not ok_run then
        error(err or "grouped scratch replay failed")
    end
    return result
end

--- Materialize a collapsed run from its member records: render the member
--- blocks in a scratch buffer, splice the rows + marks into the run's inner
--- region, and transfer the block records so toggles/live updates keep working.
---@param run pi.HistoryRun
---@return boolean
function History:_run_materialize(run)
    local summary_row = self:_run_summary_row(run)
    if not summary_row then
        return false
    end
    local inner_start = summary_row + 1
    local old = run.collapsed_inner_lines or {}
    local replay = { lines = {}, marks = {}, tool_blocks = {}, thinking_blocks = {} }
    if #run.members > 0 then
        replay = self:_run_scratch_replay(run)
    end
    local lines = replay.lines or {}
    -- Both inner views end with a trailing blank row (block footer rhythm).
    -- Recreate it when the scratch replay ended on real content (e.g. a tool
    -- that has started but not ended, or an error footer).
    if #lines > 0 and lines[#lines] ~= "" then
        local copy = {}
        for i = 1, #lines do
            copy[i] = lines[i]
        end
        copy[#copy + 1] = ""
        lines = copy
    end
    run.end_extmark = nil
    vim.api.nvim_buf_clear_namespace(self._buf, ns, inner_start, inner_start + #old)
    -- Recreate the scratch marks with FRESH ids in this buffer and remap every
    -- block reference: reusing the scratch ids would overwrite real marks that
    -- happen to share the same numeric id (ids are per-buffer, so a scratch
    -- buffer always starts at 1).
    local id_map = {}
    local new_marks = {}
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, inner_start, inner_start + #old, false, lines)
        for _, em in ipairs(replay.marks) do
            local opts = vim.deepcopy(em.opts or {})
            if opts.end_row then
                opts.end_row = inner_start + opts.end_row
            end
            opts.id = nil
            local ok, new_id = pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, inner_start + em.row, em.col, opts)
            if ok then
                if em.id then
                    id_map[em.id] = new_id
                end
                new_marks[#new_marks + 1] = { id = new_id, row = em.row, col = em.col, opts = em.opts }
            end
        end
    end)
    local function remap(id)
        if id == nil then
            return nil
        end
        return id_map[id] or id
    end
    local by_id = {}
    for _, member in ipairs(run.members) do
        if member.id then
            by_id[member.id] = member
        end
    end
    for id, block in pairs(replay.tool_blocks) do
        block.icon_extmark = remap(block.icon_extmark)
        block.name_extmark = remap(block.name_extmark)
        block.detail_extmark = remap(block.detail_extmark)
        block.spinner_extmark = remap(block.spinner_extmark)
        block.tail_extmark = remap(block.tail_extmark)
        block.live_update_extmark = remap(block.live_update_extmark)
        block.live_update_end_extmark = remap(block.live_update_end_extmark)
        block.output_extmark = remap(block.output_extmark)
        block.end_extmark = remap(block.end_extmark)
        block.run = run
        block.run_member = by_id[id]
        self._tool_blocks[id] = block
    end
    for _, block in ipairs(replay.thinking_blocks) do
        block.anchor = remap(block.anchor)
        block.virt_id = remap(block.virt_id)
        block.run = run
        self._thinking_blocks[#self._thinking_blocks + 1] = block
    end
    run.expanded_inner_lines = lines
    run.expanded_inner_marks = new_marks
    run.has_snapshot = true
    local last_row = #lines > 0 and (inner_start + #lines - 1) or summary_row
    set_single_line_extmark(self, run, math.max(last_row, summary_row))
    run.hidden = false
    run.expanded = true
    self._needs_breathing_line = true
    self:_run_render_summary(run)
    return true
end

--- Restore the run's original member blocks from the saved expanded view.
---@param run pi.HistoryRun
function History:_run_show(run)
    if not run.hidden then
        return
    end
    if not run.has_snapshot then
        return self:_run_materialize(run)
    end
    local summary_row = self:_run_summary_row(run)
    if not summary_row then
        return
    end
    local end_row = self:_run_end_row(run) or summary_row
    local inner_start = summary_row + 1
    local lines = run.expanded_inner_lines or {}
    vim.api.nvim_buf_clear_namespace(self._buf, ns, inner_start, end_row + 1)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, inner_start, end_row + 1, false, lines)
        restore_marks_with_ids(self._buf, ns, inner_start, run.expanded_inner_marks)
    end)
    -- The run's own footer lived inside the cleared range; re-anchor it on the
    -- last restored inner row (summary row when the run has no members yet).
    local last_row = #lines > 0 and (inner_start + #lines - 1) or summary_row
    set_single_line_extmark(self, run, math.max(last_row, summary_row))
    run.hidden = false
    run.expanded = true
    self._needs_breathing_line = true
    self:_run_render_summary(run)
end

--- Run a member event's buffer work against the run's expanded view, then
--- re-capture it and collapse again unless the user expanded the run.
---@param run pi.HistoryRun?
---@param fn fun()
function History:_with_run(run, fn)
    if not run or not self:_grouped() then
        return fn()
    end
    local keep_expanded = run.expanded
    if run.hidden then
        if keep_expanded then
            -- Global-expanded mode: materialization already renders every
            -- member record, including the event being applied, so fn must
            -- not render the same member a second time.
            self:_run_show(run)
            run.expanded = true
            run.hidden = false
            self:_sync_status_tools()
            self:_sync_spinner_timer()
            return
        else
            -- Collapsed run: defer member rendering until expansion. State is
            -- maintained on run.members; only the visible summary/pinned view
            -- is refreshed here.
            self:_run_render_summary(run)
            self:_sync_status_tools()
            self:_sync_spinner_timer()
            return
        end
    end
    local ok, err = pcall(fn)
    if keep_expanded then
        run.expanded = true
        run.hidden = false
        if not run.sealed and self._run == run then
            local last = self:_content_end_row()
            set_single_line_extmark(self, run, math.max(last, self:_run_summary_row(run) or 0))
        end
        self:_run_render_summary(run)
    else
        self:_run_capture(run)
        self:_run_hide(run, true)
    end
    if not ok then
        error(err)
    end
end

--- Close the open run: no further member joins it, and a collapsed run keeps
--- showing its pinned view.
function History:_run_seal()
    local run = self._run
    if not run or run.sealed then
        return
    end
    -- A run whose only member is an empty thinking block (signature-only)
    -- stayed live while the turn was in flight (spinner/activity), but a
    -- finished turn must not keep its summary row: discard it outright
    -- instead of freezing it.
    if run.empty_thinking_only and #run.members == 1 then
        self:_run_discard(run)
        return
    end
    if not run.hidden then
        -- Visible run: only a run that is not expanded needs its snapshot
        -- refreshed before collapsing; an expanded run stays visible and its
        -- snapshot is captured when the user collapses it.
        if not run.expanded then
            self:_run_capture(run)
            self:_run_hide(run, true)
        end
    end
    run.sealed = true
    self._run = nil
    self._last_sealed_run = run
    -- Freeze the row: the live activity row and its spinner go away and the
    -- duration returns to its usual place inside the summary.
    self:_run_render_summary(run)
    self:_sync_spinner_timer()
    self._needs_breathing_line = true
end

--- Revive the tail grouped run as the live open run after a live view rebuild
--- replayed an in-flight tool call (an assistant `toolCall` with no
--- `toolResult` yet).
---
--- Replay renders every member as `replay = true` and seals the run at the turn
--- boundary, which would leave the summary static (`▸ 1 step · tool`, no
--- spinner, no activity row) while the backend is still executing the call.
--- Reviving turns the last run back into the open live run only when it still
--- has unfinished tool members, rebuilds its live activity map and continues
--- the elapsed clock from the members' recorded start timestamps.
---
--- Historical / dormant replay never revives: in classic mode, with no run, when
--- the last run has no unfinished tool member, when the run was already aborted
--- (`run.aborted`, e.g. by a queued abort/error event landing before this runs),
--- or when non-blank content follows that run (an open run must be the tail
--- content), this returns false. An aborted run is never cleared or reopened.
---@return boolean revived
function History:revive_inflight_run()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return false
    end
    if not self:_grouped() then
        return false
    end
    local run = self._runs[#self._runs]
    if not run then
        return false
    end
    if run.aborted then
        return false
    end
    if self._run == run and self:_run_is_live(run) then
        return false
    end
    local unfinished = {} ---@type pi.HistoryRunMember[]
    for _, member in ipairs(run.members) do
        if member.type == "tool" and not member.finished and type(member.id) == "string" then
            unfinished[#unfinished + 1] = member
        end
    end
    if #unfinished == 0 then
        return false
    end
    -- An open run is always the tail content: finishing later members or hiding
    -- it sweeps through `_content_end_row()`, so never revive a run with
    -- non-blank content after it. Blank trailing rows (the run's own footer/
    -- breathing blank) are fine.
    local end_row = self:_run_end_row(run)
    if not end_row then
        return false
    end
    local content_end = self:_content_end_row()
    if content_end > end_row then
        local trailing = vim.api.nvim_buf_get_lines(self._buf, end_row + 1, content_end + 1, false)
        for _, line in ipairs(trailing) do
            if vim.trim(line) ~= "" then
                return false
            end
        end
    end
    self._run = run
    self._last_sealed_run = nil
    run.sealed = false
    run.replay = nil
    run.active_thinking = nil
    run.active_tools = {}
    -- The epoch start may come from an earlier finished member of the same run
    -- (`run.start_ms` records the earliest replay start), not only from the
    -- still-unfinished members.
    local earliest_started ---@type number?
    if type(run.start_ms) == "number" then
        earliest_started = run.start_ms
    end
    for _, member in ipairs(unfinished) do
        run.active_tools[member.id] = make_active_tool(member.name or "tool", member.input, member.seq, self._cwd)
        if type(member.started_at) == "number" then
            earliest_started = earliest_started and math.min(earliest_started, member.started_at) or member.started_at
        end
    end
    if earliest_started then
        local elapsed_ms = math.max(0, wall_epoch_ms() - earliest_started)
        run.elapsed_ms = elapsed_ms
        run.t0 = vim.uv.hrtime() / 1e9 - elapsed_ms / 1000
    else
        run.elapsed_ms = 0
        run.t0 = vim.uv.hrtime() / 1e9
    end
    self:_run_render_summary(run)
    if run.hidden then
        self:_run_refresh_pinned(run)
    end
    self:_sync_status_tools()
    self:_sync_spinner_timer()
    return true
end

--- Expand or collapse one run.
---@param run pi.HistoryRun
---@param expanded boolean
---@return boolean changed
function History:_run_set_expanded(run, expanded)
    if expanded then
        if not run.hidden then
            return false
        end
        self:_run_show(run)
        return true
    end
    if run.hidden then
        return false
    end
    self:_run_hide(run)
    return true
end

--- Toggle the run under the cursor. Only the summary row toggles an expanded
--- run, so `<Tab>` on a member block still reaches that block's own toggle.
---@return boolean toggled
function History:toggle_run_block()
    local win = self:win()
    if not win then
        return false
    end
    local cursor_row = vim.api.nvim_win_get_cursor(win)[1] - 1 -- 0-indexed
    for _, run in ipairs(self._runs) do
        local summary_row = self:_run_summary_row(run)
        if summary_row then
            if run.hidden then
                local end_row = self:_run_end_row(run) or summary_row
                if cursor_row >= summary_row and cursor_row <= end_row then
                    return self:_run_set_expanded(run, true)
                end
            elseif cursor_row == summary_row then
                return self:_run_set_expanded(run, false)
            end
        end
    end
    return false
end

--- Map a 0-indexed buffer row to a 1-based pending-queue index, or nil when
--- the row is not a pending-queue line. The first queue row sits one line
--- below the block extmark (past the blank margin and the optional vision row).
---@param row integer
---@return integer?
function History:pending_index_at(row)
    if not self._pending_block_extmark then
        return nil
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, self._pending_block_extmark, {})
    if not pos or not pos[1] then
        return nil
    end
    local first = pos[1] + 1
    if self._vision_pending then
        first = first + 1
    end
    local index = row - first + 1
    if index >= 1 and index <= #self._pending_queue then
        return index
    end
    return nil
end

--- Remove the pending-queue entry at a 1-based position (dd on a queue row).
---@param index integer
---@return pi.PendingQueueEntry?
function History:remove_pending_queue_entry_at(index)
    if index < 1 or index > #self._pending_queue then
        return nil
    end
    local entry = table.remove(self._pending_queue, index)
    self:_update_status_extmark()
    self:_emit_queue_count()
    return entry
end

--- Clear the status virt_lines from the history buffer.
function History:_clear_status_virt_lines()
    if self._status_extmark_id and self._buf and vim.api.nvim_buf_is_valid(self._buf) then
        pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, self._status_extmark_id)
    end
    self._status_extmark_id = nil
    self._status_virt_line_count = 0
end

--- Register the listener receiving the busy (spinner) display model.
---@param listener fun(model: pi.StatusLineBusy?)?
function History:set_status_listener(listener)
    self._status_listener = listener
end

--- Register the listener receiving the pending queue count.
---@param listener fun(count: integer)?
function History:set_queue_listener(listener)
    self._queue_listener = listener
end

--- Push the current busy display model to the statusline listener.
function History:_emit_status()
    local listener = self._status_listener
    if not listener then
        return
    end
    if not self._status_text then
        self._status_tools = nil
        listener(nil)
        return
    end
    local elapsed = ""
    if self._status_start_time then
        local secs = math.floor(vim.uv.hrtime() / 1e9 - self._status_start_time)
        if secs >= 60 then
            elapsed = " " .. math.floor(secs / 60) .. "m " .. (secs % 60) .. "s"
        elseif secs >= 1 then
            elapsed = " " .. secs .. "s"
        end
    end
    -- Concurrent tool calls (design Q2): the statusline shows the number of
    -- blocks still running, but only from N = 2 on. A lone tool is the normal
    -- case — a suffix there is noise, and keeping it off leaves every N=1 row
    -- (screenshots, snapshots, existing specs) byte-identical.
    local running = self:running_tool_count()
    local tools = running >= 2 and running or nil
    self._status_tools = tools
    listener({
        frame = self._spinner_frames[self._spinner_index],
        text = self._status_text,
        elapsed = elapsed,
        thinking = self._is_thinking,
        tools = tools,
    })
end

--- Re-emit the busy model when a tool start/end changes the displayed
--- `· N tools` suffix while a status text is present. Count changes that keep
--- the suffix hidden (0↔1) or unchanged do not trigger a full statusline
--- render; the next spinner tick still updates the frame.
function History:_sync_status_tools()
    if not self._status_text or not self._status_listener then
        return
    end
    local running = self:running_tool_count()
    local tools = running >= 2 and running or nil
    if tools == self._status_tools then
        return
    end
    self:_emit_status()
end

--- Number of tool blocks that started but have not ended yet.
---
--- Drives the spinner lifecycle (the animation must keep ticking while any
--- block is unfinished, even when the status text was cleared mid-run) and the
--- statusline's `N tools` indicator. Inline blocks count too: they are rows of
--- the same emission sequence and their end releases them.
---@return integer
function History:running_tool_count()
    local running = 0
    for _, block in pairs(self._tool_blocks) do
        if not block.finished then
            running = running + 1
        end
    end
    return running
end

--- Take the next emission sequence number for a tool block.
---
--- I2 (DESIGN.md §5.1): rows render in emission order, so the sequence is taken
--- at *dispatch* time — `tool_execution_start` arrival order — never at
--- callback time and never from completion order.
---@return integer
function History:_next_tool_seq()
    self._tool_seq = self._tool_seq + 1
    return self._tool_seq
end

--- Push the pending queue count to the statusline listener.
function History:_emit_queue_count()
    if self._queue_listener then
        self._queue_listener(#self._pending_queue)
    end
end

local LOOP_MARKER_PREFIX = "<!-- pi-loop"

--- Count marker prefixes in `text` (used to reject multiple-marker streams).
---@param text string
---@return integer
local function count_loop_marker_prefixes(text)
    if type(text) ~= "string" or text == "" then
        return 0
    end
    local count = 0
    local pos = 1
    while true do
        local start = text:find(LOOP_MARKER_PREFIX, pos, true)
        if not start then
            return count
        end
        count = count + 1
        pos = start + 1
    end
end

--- Route one self-paced assistant delta through the marker stream filter,
--- holding a trailing marker candidate in `_loop_stream_pending`.
---@param delta string
---@return string emitted
function History:_filter_loop_stream_delta(delta)
    if type(delta) ~= "string" or delta == "" then
        return ""
    end
    local pending = self._loop_stream_pending or ""
    local ok, marker = pcall(require, "pi.loop_marker")
    if not ok or type(marker) ~= "table" or type(marker.stream_filter) ~= "function" then
        self._loop_stream_pending = ""
        return pending .. delta
    end
    local call_ok, emitted, new_pending = pcall(marker.stream_filter, pending, delta)
    if not call_ok or type(emitted) ~= "string" then
        self._loop_stream_pending = ""
        return pending .. delta
    end
    self._loop_stream_pending = type(new_pending) == "string" and new_pending or ""
    if emitted == "" then
        return ""
    end
    self._loop_stream_marker_count = (self._loop_stream_marker_count or 0) + count_loop_marker_prefixes(emitted)
    return emitted
end

--- Flush or strip the pending self-paced marker tail at a stream boundary.
--- Structural boundaries pass `allow_strip = false`; assistant message ends
--- pass `true` so only a single valid trailing marker is dropped.
---@param allow_strip boolean
function History:_finish_loop_stream(allow_strip)
    if not self._loop_self_paced then
        self._loop_stream_pending = ""
        self._loop_stream_marker_count = 0
        return
    end
    local pending = self._loop_stream_pending or ""
    local count = (self._loop_stream_marker_count or 0) + count_loop_marker_prefixes(pending)
    self._loop_stream_pending = ""
    self._loop_stream_marker_count = 0
    if pending == "" then
        return
    end
    local emitted = pending
    local ok, marker = pcall(require, "pi.loop_marker")
    if ok and type(marker) == "table" and type(marker.stream_finish) == "function" then
        local call_ok, result = pcall(marker.stream_finish, pending, allow_strip == true and count <= 1)
        if call_ok and type(result) == "string" then
            emitted = result
        end
    end
    if emitted ~= "" then
        self:_queue_text_delta(emitted)
    end
end

---@param text string
function History:_append_text(text)
    -- A caller writing streamed chunks directly can split an escape sequence
    -- across calls; hold the trailing fragment until the next chunk completes
    -- it. Normal streaming already completes escapes in on_text_delta, so this
    -- state stays empty on the regular path.
    local safe, tail = split_incomplete_ansi((self._ansi_helper_tail or "") .. text)
    self._ansi_helper_tail = tail
    if safe == "" and tail ~= "" then
        return
    end
    local lines = sanitize_lines(vim.split(safe, "\n", { plain = true }))
    self:_with_pending_stripped(function()
        local last_line = vim.api.nvim_buf_line_count(self._buf) - 1
        local cur = vim.api.nvim_buf_get_lines(self._buf, last_line, last_line + 1, false)[1] or ""
        vim.api.nvim_buf_set_text(self._buf, last_line, #cur, last_line, #cur, lines)
    end)
    self:_maybe_scroll()
end

-- ---------------------------------------------------------------------------
-- Stream coalescing
--
-- Streaming RPC events (text_delta, thinking_delta, bash output, tool live
-- updates) used to each vim.schedule() their own buffer write — hundreds of
-- scheduled callbacks per response, and because every write dirties the
-- screen, roughly one redraw per delta at model streaming rates. Deltas now
-- accumulate synchronously at dispatch time and are flushed by a one-shot
-- timer at most once per History._stream_flush_ms.
--
-- Ordering with structural events (tool blocks, thinking blocks, turn
-- boundaries) is preserved exactly, even when many events dispatch inside
-- one event-loop turn: text deltas append to an open batch; every structural
-- *dispatch* seals the current batch (synchronously, so seals and callbacks
-- share one FIFO timeline); every structural *callback* pops and renders
-- exactly the batch sealed at its dispatch before mutating the buffer. The
-- timer flush only drains text while no structural callback is in flight.
--
-- Invariant: `_text_batches` always ends with one open batch. The pop in a
-- structural callback targets the batch that was open *before* its dispatch's
-- seal; if the list could be empty at seal time, the freshly pushed batch
-- itself would be popped — and any delta dispatched right after the seal
-- (e.g. the lazy assistant-block open, where on_agent_start and the first
-- on_text_delta dispatch back-to-back) would render *before* the structural
-- block (the first text chunk landed above the agent label).
-- ---------------------------------------------------------------------------

--- Whether row `row` is the tail of a structural block: a blank
--- footer/margin, or a row a block anchors (a finished block's footer row, a
--- running block's inline row, a bash block's footer).
---
--- Reads the buffer, not the last event: the answer must describe the row the
--- next text lands under, so a stale `_needs_breathing_line` hint (left over
--- from before another block's rows landed) cannot splice a newline into
--- ordinary text.
---@param row integer 0-indexed
---@return boolean
function History:_text_follows_block_tail_at(row)
    if row < 0 then
        return false
    end
    local line = vim.api.nvim_buf_get_lines(self._buf, row, row + 1, false)[1]
    if line == nil then
        return false
    end
    if line == "" then
        return true
    end
    local function anchor_row(extmark)
        if not extmark then
            return -1
        end
        return vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, extmark, {})[1] or -1
    end
    for _, blk in pairs(self._tool_blocks) do
        if anchor_row(blk.end_extmark) == row then
            return true
        end
        if blk.inline and anchor_row(blk.icon_extmark) == row then
            return true
        end
    end
    for _, blk in pairs(self._bash_blocks) do
        if anchor_row(blk.end_extmark) == row then
            return true
        end
    end
    return false
end

--- Whether the last content row is the tail of a structural block.
---@return boolean
function History:_text_follows_block_tail()
    return self:_text_follows_block_tail_at(self:_content_end_row())
end

--- Discard any withheld trailing whitespace from the current assistant stream.
function History:_drop_prose_tail()
    self._prose_tail = nil
end

---@param delta string
---@param row integer? insertion row (nil = append at the buffer end)
function History:_render_stream_text(delta, row)
    -- Strip the leading newline of the response's first delta before any
    -- grouped sealing: a whitespace/newline-only first delta renders nothing
    -- and must not close the run in front of it.
    if self._first_delta then
        self._first_delta = false
        delta = delta:gsub("^\n+", "")
        if delta == "" then
            return
        end
    end
    -- Hold the trailing ASCII whitespace of streamed prose until the next
    -- visible characters arrive. Inside a message it becomes the paragraph
    -- break before the next text; at a turn or structural boundary it is
    -- discarded, so assistant text trimmed like the TUI's content.text.trim()
    -- never leaves extra blank rows before a following tool/group block.
    local work = (self._prose_tail or "") .. delta
    local cut = #work
    while cut > 0 do
        local ch = work:sub(cut, cut)
        if ch ~= " " and ch ~= "\t" and ch ~= "\r" and ch ~= "\n" and ch ~= "\f" and ch ~= "\v" then
            break
        end
        cut = cut - 1
    end
    local body = work:sub(1, cut)
    local tail = work:sub(cut + 1)
    self._prose_tail = (tail ~= "" and tail) or nil
    if body == "" then
        if self._agent_text_chunks then
            self._agent_text_chunks[#self._agent_text_chunks + 1] = delta
        end
        return
    end
    -- Grouped render: prose ends the run in front of it.
    local sealed_run
    if self:_grouped() and self._run and not self._run.sealed then
        sealed_run = self._run
        self:_run_seal()
    end
    -- After a tool/thinking block the buffer ends on the block's tail row (a
    -- blank footer/margin, or an error footer / inline row). Prepend a newline
    -- so that row becomes the separator and the text starts on a fresh line.
    --
    -- `_needs_breathing_line` is the last-event hint, but the decision is
    -- validated against the row the text actually lands on: with concurrent
    -- blocks the hint can still be true when the adjacent row is already plain
    -- text (or a row the block no longer owns), and splicing a newline into
    -- text would show as a stray blank. Both conditions must hold.
    local tight = self:_caption_ends_content()
    local breathes = false
    if self._needs_breathing_line then
        self._needs_breathing_line = false
        local check_row = row and (row - 1) or self:_content_end_row()
        if self:_text_follows_block_tail_at(check_row) then
            body = "\n" .. body
            breathes = true
        end
    end
    if tight then
        -- Suppress the leading blank: land the text on the row directly below
        -- the preceding content (reusing it when it is already blank, or
        -- starting a fresh row under a non-blank caption such as the goal note).
        local prev_row = row and (row - 1) or self:_content_end_row()
        local prev_text = vim.api.nvim_buf_get_lines(self._buf, prev_row, prev_row + 1, false)[1] or ""
        if prev_text == "" then
            if breathes then
                body = body:sub(2)
                breathes = false
            end
        elseif not breathes then
            body = "\n" .. body
            breathes = true
        end
    end
    if self._agent_text_chunks then
        self._agent_text_chunks[#self._agent_text_chunks + 1] = (breathes and "\n" or "") .. delta
    end
    local grouped = self:_grouped()
    local append = row == nil or row >= self:_content_end_row() + 1
    local anchor
    if grouped then
        anchor = append and vim.api.nvim_buf_line_count(self._buf) or row
    end
    if append then
        self:_append_text(body)
    elseif row then
        self:_insert_stream_text_at(row, body)
    end
    if grouped and anchor then
        -- Grouped mode: a label-less segment opens at its first content row.
        -- A delta that starts with a newline lands on the row below the anchor
        -- (append: the pre-append line count); otherwise it joins the line above.
        local landing = body:sub(1, 1) == "\n" and anchor or math.max(0, anchor - 1)
        self:_open_agent_segment(landing)
        if not self._agent_text_start_row then
            self._agent_text_start_row = landing
        end
    end
    -- Appending prose at the run's trailing blank row can carry the run's
    -- right-gravity end anchor onto the new prose row. Re-anchor it on the
    -- run's last inner row so later late member events stay bounded to the run.
    if sealed_run and sealed_run.summary_extmark then
        local summary_row = self:_run_summary_row(sealed_run)
        if summary_row then
            local count = sealed_run.hidden and #(sealed_run.collapsed_inner_lines or {})
                or #(sealed_run.expanded_inner_lines or {})
            set_single_line_extmark(self, sealed_run, count > 0 and (summary_row + count) or summary_row)
        end
    end
end

--- Insert streamed text at an anchored row that sits before rows rendered
--- after the batch was sealed. Mirrors `_append_text`'s line-joining rule:
--- the first chunk appends to the preceding line, remaining lines are
--- inserted at `row`.
---@param row integer 0-indexed insertion row
---@param delta string
function History:_insert_stream_text_at(row, delta)
    local safe, tail = split_incomplete_ansi((self._ansi_helper_tail or "") .. delta)
    self._ansi_helper_tail = tail
    if safe == "" and tail ~= "" then
        return
    end
    local lines = sanitize_lines(vim.split(safe, "\n", { plain = true }))
    if #lines == 0 then
        return
    end
    self:_with_modifiable(function()
        if row > 0 then
            local prev = row - 1
            local cur = vim.api.nvim_buf_get_lines(self._buf, prev, prev + 1, false)[1] or ""
            if lines[1] ~= "" then
                vim.api.nvim_buf_set_text(self._buf, prev, #cur, prev, #cur, { lines[1] })
            end
            if #lines > 1 then
                local rest = {}
                for i = 2, #lines do
                    rest[#rest + 1] = lines[i]
                end
                vim.api.nvim_buf_set_lines(self._buf, row, row, false, rest)
            end
        else
            vim.api.nvim_buf_set_lines(self._buf, 0, 0, false, lines)
        end
    end)
    self:_update_status_extmark()
    self:_maybe_scroll()
end

--- Append a coalesced text batch to the buffer, applying the stream-position
--- transforms (first-delta newline strip, post-tool breathing line).
---@param delta string
function History:_render_text_deltas(delta)
    self:_render_stream_text(delta, nil)
end

--- Render a coalesced text batch at the anchor captured when the batch was
--- sealed: the row where the text was emitted, not wherever the buffer ends
--- when its delayed structural callback finally pops it.
---@param delta string
---@param row integer 0-indexed insertion row from the batch anchor
function History:_render_text_deltas_at(delta, row)
    self:_render_stream_text(delta, row)
end

--- Current content-end insertion row (exclusive of the pending-queue block).
---@return integer
function History:_text_emission_row()
    if self._pending_block_extmark then
        local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, self._pending_block_extmark, {})
        if pos and pos[1] then
            return pos[1]
        end
    end
    return vim.api.nvim_buf_line_count(self._buf)
end

--- Seal the current text batch at a structural dispatch. Synchronous by
--- design: the seal shares the dispatch timeline, so the batch a structural
--- callback later pops is exactly the text that preceded its event.
---
--- The seal also captures the batch's emission row as an extmark anchor. If
--- earlier structural callbacks were already in flight, the anchor has right
--- gravity so it tracks past their appended rows; with no such backlog it has
--- left gravity, staying above any rows a later structural pass renders ahead
--- of the drain (design §5.3 item 4). A lost anchor falls back to buffer end.
function History:_seal_stream_text()
    local batches = self._text_batches
    local open = batches[#batches]
    if not open then
        open = { deltas = {} }
        batches[#batches + 1] = open
    end
    if self._buf and vim.api.nvim_buf_is_valid(self._buf) and open.anchor == nil then
        local row = self:_text_emission_row()
        local ok, id = pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, row, 0, {
            right_gravity = self._structural_inflight > 0,
        })
        if ok then
            open.anchor = id
        end
    end
    batches[#batches + 1] = { deltas = {} }
    self._structural_inflight = self._structural_inflight + 1
end

--- Pop and render the batch sealed at this callback's dispatch. Every sealed
--- dispatch pops exactly once (keeping seals and callbacks FIFO-aligned), so
--- structural callbacks pop unconditionally at their top — even on early
--- returns. The batch is inserted at its seal-time anchor; only an invalid
--- anchor falls back to the buffer end.
function History:_pop_text_batch()
    self._structural_inflight = math.max(0, self._structural_inflight - 1)
    local batch = table.remove(self._text_batches, 1)
    if not batch then
        return
    end
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    local anchor = batch.anchor
    local row
    if anchor then
        row = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, anchor, {})[1]
        pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, anchor)
    end
    local deltas = batch.deltas
    if #deltas == 0 then
        return
    end
    local text = table.concat(deltas)
    if row then
        self:_render_text_deltas_at(text, row)
    else
        self:_render_text_deltas(text)
    end
end

--- Timer-side text drain. Only safe while no structural callback is in
--- flight; those drain their own sealed batch in order.
function History:_flush_stream_text()
    if self._structural_inflight > 0 then
        return
    end
    local batches = self._text_batches
    if #batches == 0 then
        return
    end
    -- Keep the always-open tail batch invariant (see above).
    self._text_batches = { { deltas = {} } }
    local flat = {}
    for _, batch in ipairs(batches) do
        if batch.anchor and self._buf and vim.api.nvim_buf_is_valid(self._buf) then
            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, batch.anchor)
        end
        vim.list_extend(flat, batch.deltas)
    end
    if #flat == 0 then
        return
    end
    self:_render_text_deltas(table.concat(flat))
end

--- Pending content needing a timer re-arm: text batches not yet drainable
--- (structural callbacks in flight) or deltas whose anchor block does not
--- exist yet (its start callback runs next loop turn).
---@return boolean
function History:_has_deferred_stream()
    for _, batch in ipairs(self._text_batches) do
        if #batch.deltas > 0 then
            return true
        end
    end
    if next(self._pending_thinking) then
        return true
    end
    if next(self._pending_bash) then
        return true
    end
    if next(self._pending_tool_updates) then
        return true
    end
    return false
end

--- Arm the one-shot flush timer (no-op when already armed).
function History:_ensure_stream_timer()
    if self._stream_timer then
        return
    end
    local timer = assert(vim.uv.new_timer())
    self._stream_timer = timer
    timer:start(
        History._stream_flush_ms,
        0,
        vim.schedule_wrap(function()
            if self._stream_timer ~= timer then
                return -- cleared while this callback was queued
            end
            self._stream_timer = nil
            timer:stop()
            timer:close()
            self:_flush_stream()
            if self:_has_deferred_stream() then
                self:_ensure_stream_timer()
            end
        end)
    )
end

--- Drain all pending streamed content. Synchronous; called from the flush
--- timer (structural handlers drain their own sealed batch via
--- _pop_text_batch instead, keeping FIFO alignment).
function History:_flush_stream()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        self._text_batches = { { deltas = {} } }
        self._pending_thinking = {}
        self._pending_bash = {}
        self._pending_tool_updates = {}
        return
    end
    self:_flush_stream_text()
    self:_flush_stream_thinking()
    self:_flush_stream_bash()
    self:_flush_tool_updates()
end

function History:_flush_stream_thinking()
    if not self._thinking_accum then
        -- on_thinking_start's scheduled callback has not run yet; keep queued.
        return
    end
    -- Drain only this block's own deltas; chunks queued for other generations
    -- (e.g. a later replayed block whose start was dispatched back-to-back)
    -- stay queued until their own start callback runs.
    local pending = self._pending_thinking[self._thinking_accum.gen]
    if not pending then
        return
    end
    self._pending_thinking[self._thinking_accum.gen] = nil
    local delta = table.concat(pending)
    local parts = vim.split(delta, "\n", { plain = true })
    self._thinking_accum.lines[#self._thinking_accum.lines] = self._thinking_accum.lines[#self._thinking_accum.lines]
        .. parts[1]
    for i = 2, #parts do
        self._thinking_accum.lines[#self._thinking_accum.lines + 1] = parts[i]
    end

    if not self._show_thinking then
        return
    end
    -- Grouped render: a collapsed run shows pinned rows only, so a thinking
    -- preview delta must not touch the buffer. The lines above still
    -- accumulate - they land when the run is expanded or frozen.
    if self:_grouped() and ((self._run and self._run.hidden) or not self._thinking_accum.anchor) then
        self:_update_status_extmark()
        return
    end
    -- Single-line: keep the header row fixed, roll the latest thinking
    -- through its inline preview (tail window) so the block stays one line.
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, self._thinking_accum.anchor, {})
    local header_offset = self._thinking_accum.leading_blank == false and 0 or 1
    local header_row = pos[1] and (pos[1] + header_offset) or nil
    if header_row then
        local flat = sanitize_line(Text.thinking_flat(self._thinking_accum.lines))
        local pw = self:_thinking_preview_width(self._thinking_accum.header_text or "")
        local preview = Text.thinking_tail(flat, pw)
        self._thinking_accum.virt_id = self:_set_thinking_preview(header_row, preview, self._thinking_accum.virt_id)
        self:_run_refresh_expanded(self._active_thinking_run)
    end
    self:_update_status_extmark()
    self:_maybe_scroll()
end

function History:_flush_stream_bash()
    if not next(self._pending_bash) then
        return
    end
    for id, chunks in pairs(self._pending_bash) do
        local block = self._bash_blocks[id]
        if block and not block.finished then
            self._pending_bash[id] = nil
            self:_apply_bash_output(block, table.concat(chunks))
        elseif not self._bash_start_pending[id] then
            -- Stray output for a block that never started (or is gone).
            self._pending_bash[id] = nil
        end
        -- else: on_bash_start's scheduled callback has not run yet; keep queued.
    end
end

function History:_flush_tool_updates()
    if not next(self._pending_tool_updates) then
        return
    end
    for id, msg in pairs(self._pending_tool_updates) do
        local block = self._tool_blocks[id]
        if block then
            local hidden_run = self:_grouped() and block.run and block.run.hidden
            if hidden_run then
                -- Collapsed run: live partial output would land in hidden rows.
                -- The final result arrives through on_tool_end.
                self._pending_tool_updates[id] = nil
            else
                self._pending_tool_updates[id] = nil
                self:_apply_tool_update(id, msg)
            end
        elseif not self._tool_start_pending[id] then
            -- Update for a tool that never started (or whose block is gone).
            self._pending_tool_updates[id] = nil
        end
        -- else: on_tool_start's scheduled callback has not run yet; keep queued.
    end
end

---@param text string
---@return boolean
function History:_agent_text_has_open_fence(text)
    local open = false
    for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
        if line:match("^%s*```") then
            open = not open
        end
    end
    return open
end

--- nvim_buf_set_lines() rejects any item containing a newline, aborting the
--- whole render with a hard error. Foreign strings can carry them: a provider
--- may return a tool call whose *name* is the model's reasoning text (live case:
--- `toolName = "bash rebase --continue\n\nLet me first check ..."`), and pi
--- forwards it verbatim. Flatten newlines at the buffer write boundary so a
--- malformed upstream string can never take the buffer down. Only newlines are
--- touched — leading whitespace is meaningful (code blocks, indentation).
--- INVARIANT: the flatten must be byte-length-preserving (one control char →
--- one space, never a run → one space). Renderers size their highlight
--- extmarks from the original text (`end_col = #line`); a buffer line that
--- ends up shorter than the original makes nvim_buf_set_extmark throw
--- "Invalid 'end_col': out of range" (real crash: tool output containing
--- progress-bar residue like "\r\r").
---@param lines string[]
---@return string[] same table when clean, otherwise a sanitized copy
local function flatten_newlines(lines)
    local dirty = false
    for _, line in ipairs(lines) do
        if type(line) == "string" and line:find("[\r\n]") then
            dirty = true
            break
        end
    end
    if not dirty then
        return lines
    end
    local out = {}
    for i, line in ipairs(lines) do
        out[i] = type(line) == "string" and (line:gsub("[\r\n]", " ")) or line
    end
    return out
end

---@param lines_list string[]
---@return integer start_row 0-indexed row where the first line was placed
function History:_append_lines(lines_list)
    local start_row = 0
    lines_list = sanitize_lines(flatten_newlines(lines_list))
    self:_with_pending_stripped(function()
        local line_count = vim.api.nvim_buf_line_count(self._buf)
        if line_count == 1 then
            local first = vim.api.nvim_buf_get_lines(self._buf, 0, 1, false)[1]
            if first == "" then
                vim.api.nvim_buf_set_lines(self._buf, 0, 1, false, lines_list)
                start_row = 0
                return
            end
        end
        start_row = line_count
        vim.api.nvim_buf_set_lines(self._buf, line_count, line_count, false, lines_list)
    end)
    self:_maybe_scroll()
    return start_row
end

--- Insert lines at a specific row instead of appending at the buffer end.
--- Used by on_tool_end to place output inside the correct tool block when
--- multiple tools run in parallel.
---@param row integer 0-indexed row to insert before
---@param lines_list string[]
---@return integer start_row 0-indexed row where the first line was placed
---@return integer next_row row after the last inserted line (for chaining)
function History:_insert_lines(row, lines_list)
    lines_list = sanitize_lines(flatten_newlines(lines_list))
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, row, row, false, lines_list)
    end)
    self:_update_status_extmark()
    self:_maybe_scroll()
    return row, row + #lines_list
end

--- Replace a contiguous row range in place. Stale extmarks inside the range
--- are cleared first; the caller re-applies its own marks on the new text.
--- Used by tool renderers that rewrite their on_start region when the tool
--- ends (dispatch_subagents: task tree -> status rows).
---@param row_start integer 0-indexed first row (inclusive)
---@param row_finish integer 0-indexed row after the last one (exclusive)
---@param lines_list string[]
function History:_replace_lines(row_start, row_finish, lines_list)
    lines_list = sanitize_lines(flatten_newlines(lines_list))
    self:_with_modifiable(function()
        vim.api.nvim_buf_clear_namespace(self._buf, ns, row_start, row_finish)
        vim.api.nvim_buf_set_lines(self._buf, row_start, row_finish, false, lines_list)
    end)
    self:_update_status_extmark()
    self:_maybe_scroll()
end

--- Available display columns for the single-line thinking preview.
---@return integer
function History:_thinking_preview_width(header_text)
    local w = 80
    if self._win and vim.api.nvim_win_is_valid(self._win) then
        w = vim.api.nvim_win_get_width(self._win)
    end
    local reserved = vim.fn.strdisplaywidth(header_text) + 3
    return math.max(16, w - reserved)
end

--- Set (or clear) the end-of-line preview virtual text on a thinking header row.
---
--- Uses `virt_text_pos = "eol"` on purpose, not `"inline"`. An inline virt_text
--- counts toward the line's wrap width, so when the preview contains long
--- space-less runs (e.g. `pcall(vim.api.nvim_win_set_config)`) or wide glyphs,
--- the header line wraps onto a second screen line. Worse, Neovim computes the
--- wrap width with utf8proc char widths while the real terminal font often
--- renders nerd icons and ambiguous-width chars (the thinking icon, `…`) one
--- cell wider; that mismatch makes the *rendered* width oscillate between the
--- window width and width+1 as the rolling preview changes, so the header
--- flickers between one and two wrapped lines. An `eol` virt_text does not
--- participate in wrap width at all — it is drawn after the line and clipped at
--- the window edge — so the header always stays a single screen line regardless
--- of preview width or glyph-width mismatch. Visually it is nearly identical to
--- inline (the preview still sits right after a short header) and the hard clip
--- matches the existing tail truncation (which adds no ellipsis either).
---@param row integer 0-indexed header row
---@param text string? preview text; nil clears
---@return integer? virt_id
function History:_set_thinking_preview(row, text, virt_id)
    text = sanitize_line(text)
    if text == "" then
        if virt_id then
            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, virt_id)
        end
        return nil
    end
    local line = vim.api.nvim_buf_get_lines(self._buf, row, row + 1, false)[1] or ""
    local opts = {
        virt_text = { { "  " .. text, "PiThinkingPreview" } },
        virt_text_pos = "eol",
    }
    if virt_id then
        opts.id = virt_id
    end
    return vim.api.nvim_buf_set_extmark(self._buf, ns, row, #line, opts)
end

--- Header text for a finished thinking block. Measured blocks under a
--- second carry no fabricated `0s` duration and read as a bare `Thought`,
--- like unmeasured (replayed) blocks.
---@param measured boolean whether the elapsed time is a live measurement
---@param start_time number accumulator start time (hrtime seconds)
---@return string
local function thinking_header(measured, start_time)
    if not measured then
        return "Thought"
    end
    local elapsed = math.floor(vim.uv.hrtime() / 1e9 - start_time)
    if elapsed >= 60 then
        return "Thought for " .. math.floor(elapsed / 60) .. "m " .. (elapsed % 60) .. "s"
    elseif elapsed >= 1 then
        return "Thought for " .. elapsed .. "s"
    end
    return "Thought"
end

---@param header string
---@param content string[]
---@param leading_blank? boolean nil/true adds the leading blank row above the header
---@return string[]
function History:_build_thinking_block(header, content, leading_blank)
    local label = sanitize_line(Config.options.labels.thinking)
    local indent = "  "
    local result = {} ---@type string[]
    if leading_blank ~= false then
        result[#result + 1] = ""
    end
    result[#result + 1] = sanitize_line(label .. " " .. header)
    for _, line in ipairs(content) do
        result[#result + 1] = indent .. sanitize_line(line)
    end
    result[#result + 1] = ""
    return result
end

---@param start_row integer
---@param count integer
function History:_apply_thinking_hl(start_row, count)
    for i = 0, count - 1 do
        local line = vim.api.nvim_buf_get_lines(self._buf, start_row + i, start_row + i + 1, false)[1] or ""
        vim.api.nvim_buf_set_extmark(self._buf, ns, start_row + i, 0, {
            end_col = #line,
            hl_group = "PiThinking",
        })
    end
end

---@param block_lines string[]
---@param anchor integer extmark id
function History:_insert_thinking_block(block_lines, anchor)
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, anchor, {})
    local row = pos[1]
    if not row then
        -- Anchor gone (buffer wiped/rebuilt): nothing to insert against.
        return
    end
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, row, row, false, block_lines)
    end)
    self:_apply_thinking_hl(row + 1, #block_lines - 2)
    self:_update_status_extmark()
    self:_maybe_scroll()
end

---@param line_count integer
---@param anchor integer extmark id
function History:_remove_thinking_block(line_count, anchor)
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, anchor, {})
    local anchor_row = pos[1]
    if not anchor_row then
        -- Anchor gone (buffer wiped/rebuilt): nothing to remove.
        return
    end
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, anchor_row, anchor_row + line_count, false, {})
    end)
    self:_update_status_extmark()
    self:_maybe_scroll()
end

---@return integer
function History:buf()
    return self._buf
end

---@return integer
function History:ns()
    return ns
end

---@param win integer?
function History:set_win(win)
    self._win = win
    if not win then
        -- Window closed: the next open starts pinned to the latest content.
        self._auto_follow = true
        self._pending_cursor = nil
    else
        -- The window a session reopens in need not be the width the buffer was
        -- rendered for: re-pad the right-aligned user blocks and refit hidden
        -- pinned runs (both no-ops when there is nothing tracked or the width
        -- is unchanged).
        self:_schedule_user_realign()
        self:_schedule_run_realign()
    end
end

---@return integer?
function History:win()
    if self._win and vim.api.nvim_win_is_valid(self._win) then
        return self._win
    end
    return nil
end

---@alias pi.Status { type: "agent", text: string } | { type: "compaction", text?: string } | { type: "summary", text: string }

---@param status pi.Status?
---@param start_time? number Existing run clock (`vim.uv.hrtime()/1e9`); idle→busy uses this instead of now.
function History:set_status(status, start_time)
    vim.schedule(function()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end

        local text ---@type string?
        if status then
            if status.type == "compaction" then
                local s = spinner.compaction
                self._spinner_frames = s.frames
                self._spinner_rate = s.refresh_rate
                -- A summarisation retry carries its own text (`summary retry
                -- 2/3 (429)`); the plain compaction start does not.
                text = (type(status.text) == "string" and status.text ~= "") and status.text or "Compacting…"
            else
                self:_pick_spinner()
                text = status.text
            end
        else
            self:_pick_spinner()
        end

        if text == self._status_text then
            return
        end
        -- The elapsed counter measures the whole busy period (the agent run),
        -- not the current status text. Mid-run text changes (compaction,
        -- retry, the post-compaction agent_start) must keep the start time;
        -- only a real idle transition (nil) restarts it (issue #93).
        local was_busy = self._status_text ~= nil
        self._status_text = text
        if text then
            if not was_busy then
                if type(start_time) == "number" then
                    self._status_start_time = start_time
                else
                    self._status_start_time = math.floor(vim.uv.hrtime() / 1e9)
                end
            end
        else
            self._status_start_time = nil
        end
        self._spinner_index = 1
        self:_emit_status()
        -- Force scroll (bypass _scroll_scheduled guard) so the turn start is
        -- visible even if a prior scroll is still pending.
        if text and self:_should_auto_scroll() then
            self:_scroll_to_bottom()
        else
            self:_maybe_scroll()
        end

        -- Stop existing timer — rate may have changed between spinner types.
        if self._spinner_timer then
            self._spinner_timer:stop()
            self._spinner_timer:close()
            self._spinner_timer = nil
        end
        self:_sync_spinner_timer()
    end)
end

--- Re-evaluate the spinner animation timer.
---
--- The animation has two independent consumers: the statusline busy text and
--- every unfinished tool block's header spinner. A mid-run status reset
--- (compaction, retry) clears `_status_text` while a tool keeps running, so the
--- condition is "some status text OR some block still unfinished" — never the
--- text alone, which used to freeze running tool spinners (design §5.3 item 6).
--- Called from set_status (text/rate changes) and from the tool block
--- start/end paths (block count changes), so the timer covers both lifetimes.
function History:_sync_spinner_timer()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    -- An open live run animates its summary row, so it holds the timer even when
    -- no status text and no tool block are busy (pure thinking, model waiting).
    local open_run = self._run
    local wanted = self._status_text ~= nil
        or self:running_tool_count() > 0
        or (open_run ~= nil and self:_run_is_live(open_run))
    if not wanted then
        if self._spinner_timer then
            self._spinner_timer:stop()
            self._spinner_timer:close()
            self._spinner_timer = nil
        end
        return
    end
    if self._spinner_timer then
        return
    end
    local timer = assert(vim.uv.new_timer())
    self._spinner_timer = timer
    timer:start(
        self._spinner_rate,
        self._spinner_rate,
        vim.schedule_wrap(function()
            if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
                -- The buffer was wiped while the run was busy: stop the
                -- timer, otherwise it would keep ticking (and re-arm)
                -- forever on a dead buffer.
                if self._spinner_timer then
                    self._spinner_timer:stop()
                    self._spinner_timer:close()
                    self._spinner_timer = nil
                end
                return
            end
            self._spinner_index = self._spinner_index % #self._spinner_frames + 1
            if self._status_text then
                self:_emit_status()
            end
            -- Animate tool header spinners
            local frame = self._spinner_frames[self._spinner_index]
            for _, blk in pairs(self._tool_blocks) do
                if blk.spinner_extmark and not blk.finished then
                    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, blk.spinner_extmark, {})
                    if pos[1] then
                        vim.api.nvim_buf_set_extmark(self._buf, ns, pos[1], pos[2] or 0, {
                            id = blk.spinner_extmark,
                            virt_text = { { "  " .. frame, "PiToolRunning" } },
                            virt_text_pos = "inline",
                        })
                    end
                end
            end
            -- The open run's summary row animates from this same tick: one frame,
            -- one cadence, no second timer.
            local live_run = self._run
            if live_run and self:_run_is_live(live_run) then
                self:_run_sync_live(live_run)
            end
        end)
    )
end

--- Find and render all markdown tables in the given buffer range.
--- Skips tables inside fenced code blocks.
---@param from_row integer 0-indexed
---@param to_row integer 0-indexed (inclusive)
function History:_render_tables(from_row, to_row)
    if from_row > to_row then
        return
    end
    local all_lines = vim.api.nvim_buf_get_lines(self._buf, from_row, to_row + 1, false)
    ---@type pi.MdTable[]
    local tables = {}
    local in_fence = false
    local i = 1
    while i <= #all_lines do
        local line = all_lines[i]
        if line:match("^```") then
            in_fence = not in_fence
            i = i + 1
        elseif in_fence then
            i = i + 1
        else
            local trimmed = vim.trim(line)
            if trimmed:match("^|.+|$") then
                local block = { line }
                local j = i + 1
                while j <= #all_lines do
                    local nt = vim.trim(all_lines[j])
                    if nt:match("^|.+|$") then
                        block[#block + 1] = all_lines[j]
                        j = j + 1
                    else
                        break
                    end
                end
                if #block >= 3 then
                    local tbl = parse_table(block, from_row + i - 1)
                    if tbl then
                        tables[#tables + 1] = tbl
                    end
                end
                i = j
            else
                i = i + 1
            end
        end
    end
    -- Render in reverse order so earlier row indices remain valid.
    for t = #tables, 1, -1 do
        self:_render_md_table(tables[t])
    end
end

--- Replace a parsed markdown table with box-drawing rendered lines and extmarks.
---@param tbl pi.MdTable
function History:_render_md_table(tbl)
    local widths = tbl.widths
    local aligns = tbl.aligns

    -- Build replacement lines (same count as original).
    local new_lines = {}
    new_lines[1] = table_row(tbl.header, widths, aligns)
    new_lines[2] = table_border(widths, "├", "┼", "┤", "─")
    for _, row in ipairs(tbl.rows) do
        new_lines[#new_lines + 1] = table_row(row, widths, aligns)
    end

    local top = table_border(widths, "┌", "┬", "┐", "─")
    local bot = table_border(widths, "└", "┴", "┘", "─")

    -- Replace buffer lines.
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, tbl.start_row, tbl.end_row + 1, false, new_lines)
    end)

    -- Top border (virtual line above first row).
    vim.api.nvim_buf_set_extmark(self._buf, ns, tbl.start_row, 0, {
        virt_lines = { { { top, "PiTableBorder" } } },
        virt_lines_above = true,
    })

    -- Bottom border (virtual line below last row).
    local last_row = tbl.start_row + #new_lines - 1
    vim.api.nvim_buf_set_extmark(self._buf, ns, last_row, 0, {
        virt_lines = { { { bot, "PiTableBorder" } } },
    })

    -- Highlights.
    for i, line in ipairs(new_lines) do
        local row = tbl.start_row + i - 1
        if i == 1 then
            -- Header: bold on the whole line, border color on │ at higher priority.
            vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
                end_col = #line,
                hl_group = "PiTableHeader",
                priority = 100,
            })
            highlight_table_pipes(self._buf, ns, row, line)
        elseif i == 2 then
            -- Separator: full border color.
            vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
                end_col = #line,
                hl_group = "PiTableBorder",
            })
        else
            -- Data rows: border color on │ only.
            highlight_table_pipes(self._buf, ns, row, line)
        end
    end
end

--- User message alignment (`pi.Options.user_message_align`)
---
--- Neovim cannot right-align a *buffer* line: the only right-anchored text it
--- draws is virtual text (`virt_text_pos = "right_align"`), which cannot carry
--- selectable body lines with real highlights, and a soft-wrapped line restarts
--- its continuation at column 0. Right alignment is therefore written into the
--- buffer as padding, which has three consequences:
---
---   * a right-aligned message is a **block**: its widest line (the label
---     included — it is the block's header) sets the block width, and every
---     line gets the SAME left padding. The text is therefore left-aligned
---     inside a box that is itself flush right, which is what a chat app looks
---     like: the longest line ends on the right edge, the short ones start on
---     the same left column.
---   * the block width is capped by `pi.Options.user_message_max_width` (a
---     fraction of the history width or a column count; 0 = no cap) so a
---     right-aligned message never spans a wide window. Body lines are
---     word-wrapped to that width (`Text.wrap_words`, the same reason error and
---     tool output are hard-wrapped: a soft-wrapped continuation would restart
---     at column 0 and escape the block).
---   * the padding is width-dependent, so every right-aligned block keeps its
---     `pi.UserBlockSpec` and is re-rendered when the window width changes
---     (`_realign_user_blocks`), keeping it flush right after a split resize,
---     zen mode or a float layout change. The cap is re-resolved per pass, so a
---     fractional cap follows the window.
---
--- The default left alignment renders exactly as it did before this option
--- existed (same `"  "` indent, same extmarks), stores no spec and creates no
--- autocmd.

---@class pi.UserBlockMark
---@field row integer 0-based row offset inside the block's rendered lines
---@field start_col integer byte column where the highlight starts
---@field end_col integer byte column where the highlight ends
---@field hl string highlight group

--- Everything needed to render one user message block at any window width.
---@class pi.UserBlockSpec
---@field align "left"|"right"
---@field icon string user label glyph
---@field time_str string formatted timestamp
---@field queue_tag string trailing steer/follow-up tag ("" when absent)
---@field queue_hl? string highlight group for `queue_tag`
---@field loop_tag string trailing timed-loop tag ("" when absent)
---@field loop_hl? string highlight group for `loop_tag`
---@field body string[] the message's raw lines (unindented, unwrapped)
---@field image_info? string "N images attached" line
---@field lead integer blank rows before the label (1 normally, 2 with `turn_separator`)

--- One rendered right-aligned user message, kept so a resize can re-pad it.
---@class pi.UserBlock
---@field anchor integer extmark id in `align_ns` tracking the block's first row
---@field spec pi.UserBlockSpec
---@field width integer text-area width the current lines were rendered for
---@field line_count integer number of buffer rows the block currently occupies

---@return "left"|"right"
local function user_message_align()
    return Config.options.user_message_align == "right" and "right" or "left"
end

--- Right edge of the padding: one column of margin, so a padded line can never
--- wrap into a phantom continuation line.
---@param width integer
---@return integer
local function right_edge(width)
    return math.max(1, width - 1)
end

--- The width budget for one right-aligned block, in columns.
---
--- `ceiling` is what the window allows: the text area minus the right margin
--- and the one column of headroom for fonts that draw a PUA glyph a cell wider
--- than utf8proc reports (the same note as the thinking preview). `wrap` is
--- where the body wraps, from `pi.Options.user_message_max_width` — a fraction
--- of the history width (<= 1, so `1` is the whole column), a column count
--- (> 1), or 0/nil for no cap — clamped to the ceiling. `min` is
--- `pi.Options.user_message_min_width`, the narrowest a box may get (0 = the
--- content decides); it also lifts a cap that would fall below it, so the body
--- always has room for the minimum.
---@class pi.UserBlockLimits
---@field ceiling integer hard limit: the window's text area minus its margins
---@field wrap integer width the body is wrapped to
---@field min integer floor on the block's width

---@param width integer history text-area width
---@return pi.UserBlockLimits
local function block_limits(width)
    local ceiling = math.max(8, right_edge(width) - 2)
    local min = Config.options.user_message_min_width
    if type(min) ~= "number" or min <= 0 then
        min = 0
    else
        min = math.min(math.floor(min), ceiling)
    end
    local wrap = ceiling
    local max = Config.options.user_message_max_width
    if type(max) == "number" and max > 0 then
        local cols = max <= 1 and math.floor(width * max) or math.floor(max)
        wrap = math.max(8, math.min(ceiling, cols))
    end
    return { ceiling = ceiling, wrap = math.max(wrap, min), min = min }
end

--- One line of a right-aligned block: `text` pushed right by the block's
--- shared left padding. Using one `shift` for every line is what makes the
--- text left-aligned inside a block that is itself flush right.
---@param text string
---@param shift integer byte count of the padding (ASCII spaces)
---@return string
local function block_line(text, shift)
    if shift <= 0 then
        return text
    end
    return string.rep(" ", shift) .. text
end

--- Render a user message block: leading gap, label, body, attachment line.
---
--- With `"right"` alignment the block is laid out as a box: the widest line
--- (label included — it is the block's header and must not stick out to the
--- left of the body) sets the box width, bounded by `block_limits`: never wider
--- than the cap, never narrower than the minimum, and never past the window
--- ceiling. The whole box is pushed to the right edge, so every line starts at
--- the same column and the widest one ends on the edge. A box narrower than the
--- cap stays flush right instead of growing out to it, and the label is a floor
--- rather than a target: a timestamp + steer tag wider than the cap widens the
--- box instead of being cut. The body is word-wrapped to `wrap`.
---@param spec pi.UserBlockSpec
---@param width integer text-area width of the history window in columns
---@return string[] lines
---@return pi.UserBlockMark[] marks highlight spans, rows relative to `lines`
local function build_user_block(spec, width)
    local right = spec.align == "right"
    local lines = {}
    for _ = 1, spec.lead do
        lines[#lines + 1] = ""
    end
    local label = spec.icon .. " " .. spec.time_str .. spec.queue_tag .. (spec.loop_tag or "")
    local body = spec.body
    local shift = 0
    if right then
        local lim = block_limits(width)
        local body_max = 0
        local wrapped = {}
        for _, raw in ipairs(body) do
            for _, chunk in ipairs(Text.wrap_words(raw, lim.wrap)) do
                wrapped[#wrapped + 1] = chunk
                body_max = math.max(body_max, vim.fn.strdisplaywidth(chunk))
            end
        end
        body = wrapped
        -- The box hugs its widest line, floored at the configured minimum and
        -- at the label (the header is never capped or cut), capped at `wrap`
        -- for the body and at the ceiling for everything.
        local box = math.max(vim.fn.strdisplaywidth(label), lim.min, math.min(body_max, lim.wrap))
        box = math.min(box, lim.ceiling)
        shift = math.max(0, right_edge(width) - box)
    end
    -- Label: icon, timestamp, optional steer/follow-up tag. Left-aligned inside
    -- the block, so it reads as the header of the same box.
    local label_row = #lines
    local label_text = right and block_line(label, shift) or label
    lines[#lines + 1] = label_text
    local time_start = shift + #spec.icon + 1
    ---@type pi.UserBlockMark[]
    local marks = {
        { row = label_row, start_col = shift, end_col = shift + #spec.icon, hl = "PiUserMessageLabel" },
        { row = label_row, start_col = time_start, end_col = time_start + #spec.time_str, hl = "PiMessageDateTime" },
    }
    if spec.queue_hl then
        marks[#marks + 1] = {
            row = label_row,
            start_col = time_start + #spec.time_str,
            end_col = time_start + #spec.time_str + #spec.queue_tag,
            hl = spec.queue_hl,
        }
    end
    if spec.loop_hl then
        marks[#marks + 1] = {
            row = label_row,
            start_col = time_start + #spec.time_str + #spec.queue_tag,
            end_col = shift + #label,
            hl = spec.loop_hl,
        }
    end
    lines[#lines + 1] = ""
    -- Body: two-space indent when left, the block's shared left padding when
    -- right (blank rows stay truly empty, never padded).
    for _, raw in ipairs(body) do
        local text
        if not right then
            text = "  " .. raw
        elseif raw == "" then
            text = ""
        else
            text = block_line(raw, shift)
        end
        lines[#lines + 1] = text
        -- Color user body text with the user role hue (Title.fg). The span
        -- starts on the block's left column: the padding is empty space, not
        -- text.
        if #text > 0 then
            marks[#marks + 1] = { row = #lines - 1, start_col = shift, end_col = #text, hl = "PiUserBody" }
        end
    end
    if spec.image_info then
        local text = right and block_line(spec.image_info, shift) or spec.image_info
        lines[#lines + 1] = ""
        lines[#lines + 1] = text
        marks[#marks + 1] = { row = #lines - 1, start_col = shift, end_col = #text, hl = "PiMessageAttachments" }
    end
    return lines, marks
end

---@param msg string
---@param timestamp? number
---@param image_count? integer
---@param queue_type? "steer"|"follow_up"
---@param loop_meta? { id?: string, iteration?: integer, self_paced?: boolean }
function History:add_user_message(msg, timestamp, image_count, queue_type, loop_meta)
    self:_finish_loop_stream(false)
    local self_paced = type(loop_meta) == "table" and loop_meta.self_paced == true
    if type(msg) == "string" and msg:find("<!-- pi-loop-instruction", 1, true) then
        local ok, marker = pcall(require, "pi.loop_marker")
        if ok and type(marker) == "table" and type(marker.strip_instruction) == "function" then
            local clean, stripped = marker.strip_instruction(msg)
            if stripped then
                msg = clean
                self_paced = true
            end
        end
    end
    self._loop_self_paced = self_paced
    self._loop_stream_pending = ""
    self._loop_stream_marker_count = 0
    -- A user message starts a new turn: the next assistant message labels it.
    -- Reset synchronously so a queued on_agent_start cannot read a stale flag.
    self._agent_label_rendered = false
    self._pending_agent_segment = false
    self._segment_start_row = nil
    self:_seal_stream_text()
    vim.schedule(function()
        self:_pop_text_batch()
        self:_drop_prose_tail()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        -- Grouped render: a user message ends the previous turn's run.
        if self:_grouped() then
            self:_run_seal()
        end
        self._current_turn_first_agent_response_extmark_id = nil
        self._current_turn_last_agent_response_extmark_id = nil
        local had_content = self._has_conversation_content
        self:_begin_conversation_content()
        local icon = sanitize_line(Config.options.labels.user_message)
        local has_message_text = msg ~= ""
        local msg_lines = has_message_text and vim.split(msg, "\n", { plain = true }) or {}
        for i, line in ipairs(msg_lines) do
            msg_lines[i] = sanitize_line(line)
        end
        -- Treesitter highlights fenced code blocks — an unclosed fence bleeds
        -- into everything below. We track fence parity and auto-close if odd.
        --
        -- Outside a fence, pi's stored mention expansion is rendered back as the
        -- mention the user typed: a live message carries `@path`, but a replayed
        -- one (resume, compaction rebuild) carries what pi stored in the
        -- transcript, `[directory: path/]` / `[file: path, line: N]`. Code is
        -- left byte-identical — a pasted snippet may legitimately contain it.
        local fences = 0
        for i, line in ipairs(msg_lines) do
            if line:match("^```") then
                fences = fences + 1
            elseif fences % 2 == 0 then
                msg_lines[i] = Mentions.display(line)
            end
        end
        -- Copy source: the preferred form, without the auto-closed fence below.
        local display_msg = table.concat(msg_lines, "\n")
        if fences % 2 == 1 then
            msg_lines[#msg_lines + 1] = "```"
        end
        local time = timestamp or (os.time() * 1000)
        local time_str = format_time(time)
        local queue_tag = ""
        local queue_tag_hl = nil
        if queue_type == "steer" then
            queue_tag = "  " .. sanitize_line(Config.options.labels.steer_message)
            queue_tag_hl = "PiSteerDelivered"
        elseif queue_type == "follow_up" then
            queue_tag = "  " .. sanitize_line(Config.options.labels.follow_up_message)
            queue_tag_hl = "PiFollowUpDelivered"
        end
        local loop_tag = ""
        local loop_tag_hl = nil
        if type(loop_meta) == "table" and loop_meta.id ~= nil then
            loop_tag = "  "
                .. sanitize_line(Config.options.labels.loop_message)
                .. " loop "
                .. sanitize_line(tostring(loop_meta.id))
                .. " · #"
                .. tostring(loop_meta.iteration or 1)
            loop_tag_hl = "PiLoopMessageLabel"
        end
        local spec = {
            align = user_message_align(),
            icon = icon,
            time_str = time_str,
            queue_tag = queue_tag,
            queue_hl = queue_tag_hl,
            loop_tag = loop_tag,
            loop_hl = loop_tag_hl,
            body = msg_lines,
            image_info = (image_count and image_count > 0) and format_attachment_info(image_count) or nil,
            -- Turn gap: extra blank line when turn_separator is on
            lead = (had_content and Config.options.turn_separator) and 2 or 1,
        }
        local width = self:_history_width()
        local lines, marks = build_user_block(spec, width)
        local start = self:_append_lines(lines)
        local label_row = start + spec.lead
        -- Turn anchor: the user label row is where `[[` / `]]` land. An extmark
        -- (not a row number) so streaming appends, tool-block expand/collapse
        -- and startup-block toggles all move it correctly.
        local anchor = vim.api.nvim_buf_set_extmark(self._buf, turn_ns, label_row, 0, { right_gravity = true })
        self._turn_anchors[#self._turn_anchors + 1] = anchor
        -- Copy source: the text as authored, and in the form the buffer shows.
        -- The rendered body cannot be used for this (it is indented/padded and
        -- its markdown tables are drawn as box art), so the entry keeps the
        -- original string. `display_msg` is `msg` with pi's mention expansions
        -- restored (`@legado-server/`), so pasting a `gy` copy back into the
        -- prompt re-expands exactly as when the message was first sent.
        self:_register_entry("user", label_row, has_message_text and display_msg or "")
        self:_apply_user_marks(start, marks)
        -- Right alignment is width-dependent: keep the spec so a resize can
        -- re-render the block. The default left alignment stores nothing.
        if spec.align == "right" then
            self:_track_user_block(spec, start, #lines, width)
        end
        self:_scroll_to_bottom()
    end)
end

--- Apply a block's highlight marks at `row` (the block's first buffer row).
---@param row integer 0-based row the block starts at
---@param marks pi.UserBlockMark[]
function History:_apply_user_marks(row, marks)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    for _, mark in ipairs(marks) do
        vim.api.nvim_buf_set_extmark(self._buf, ns, row + mark.row, mark.start_col, {
            end_col = mark.end_col,
            hl_group = mark.hl,
        })
    end
end

--- Start tracking a right-aligned block so a window resize can re-pad it.
---@param spec pi.UserBlockSpec
---@param row integer 0-based row the block's first line was placed at
---@param line_count integer rows the block occupies now
---@param width integer text-area width the block was rendered for
function History:_track_user_block(spec, row, line_count, width)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    -- right_gravity = true (the default), and this is load-bearing: a mark that
    -- sits exactly on the end boundary of a replaced range is carried to the
    -- range's start by `nvim_buf_set_lines` (delete, then insert) when its
    -- gravity points left. The anchor of the NEXT user block sits exactly
    -- there, so with left gravity a realign of block N moved block N+1's anchor
    -- onto block N and the following pass rewrote block N with block N+1's
    -- text. With right gravity the boundary mark follows the inserted lines and
    -- stays on its own content, which is what we want; the mark's own block is
    -- re-anchored explicitly in `_realign_user_blocks`.
    local anchor = vim.api.nvim_buf_set_extmark(self._buf, align_ns, row, 0, { right_gravity = true })
    self._user_blocks[#self._user_blocks + 1] = {
        anchor = anchor,
        spec = spec,
        width = width,
        line_count = line_count,
    }
    self:_ensure_realign_autocmd()
end

--- Create this History's resize watcher (once, with its first right-aligned
--- block or pinned hidden run). It removes itself the first time it fires
--- after the buffer was wiped, so a closed tab leaves no autocmd behind.
function History:_ensure_realign_autocmd()
    if self._realign_aucmd then
        return
    end
    local id
    id = vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
        group = align_group,
        callback = function()
            if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
                pcall(vim.api.nvim_del_autocmd, id)
                self._realign_aucmd = nil
                return
            end
            self:_schedule_user_realign()
            self:_schedule_run_realign()
        end,
    })
    self._realign_aucmd = id
end

--- Queue a realign pass for the next event-loop tick. A drag resize fires
--- `WinResized` dozens of times and every pass rewrites buffer rows, so the
--- passes are coalesced into one per tick.
function History:_schedule_user_realign()
    if self._realign_pending or not self._user_blocks or #self._user_blocks == 0 then
        return
    end
    self._realign_pending = true
    vim.schedule(function()
        self._realign_pending = false
        self:_realign_user_blocks()
    end)
end

--- Queue a refit of hidden pinned runs for the next event-loop tick. Coalesced
--- like user-block realign so a drag resize rebuilds each run at most once.
function History:_schedule_run_realign()
    if self._run_realign_pending or not self._runs or #self._runs == 0 then
        return
    end
    self._run_realign_pending = true
    vim.schedule(function()
        self._run_realign_pending = false
        self:_realign_hidden_runs()
    end)
end

--- Refit every hidden (collapsed) run whose pinned rows were built for another
--- history width. No-op without a valid buffer/window or any runs.
function History:_realign_hidden_runs()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    if not self:win() or not self._runs or #self._runs == 0 then
        return
    end
    local width = self:_history_width()
    for _, run in ipairs(self._runs) do
        if run.hidden and not run.expanded and run.pinned_width ~= width then
            self:_run_refresh_pinned(run)
        end
    end
end

--- The anchor namespaces a user block owns.
--- `_realign_user_blocks` rewrites the whole block, and `nvim_buf_set_lines`
--- collapses the extmarks inside a replaced range (to its end when
--- `right_gravity` is on), which would move a turn anchor off its label row and
--- break `[[` / `]]` and `yy`. They are captured and written back explicitly.
--- `right_gravity` is the fallback for a mark whose gravity cannot be read; the
--- captured value wins, because a grouped segment entry is left-gravity (see
--- `_open_agent_segment`) and must keep it to stay on its content row.
local BLOCK_ANCHORS = {
    { ns = turn_ns, right_gravity = true },
    { ns = entry_ns, right_gravity = true },
    { ns = align_ns, right_gravity = true },
}

--- Remember the anchors inside `[from_row, to_row)` so they can be restored
--- after the range is rewritten.
---@param buf integer
---@param from_row integer 0-based first row of the range
---@param to_row integer 0-based row after the last one
---@return { ns: integer, id: integer, row: integer, col: integer, right_gravity: boolean }[]
local function capture_block_anchors(buf, from_row, to_row)
    local out = {}
    if to_row <= from_row then
        return out
    end
    for _, spec in ipairs(BLOCK_ANCHORS) do
        local marks = vim.api.nvim_buf_get_extmarks(buf, spec.ns, { from_row, 0 }, { to_row - 1, -1 }, {})
        for _, mark in ipairs(marks) do
            -- `nvim_buf_get_extmarks` does not report gravity; read it per mark so
            -- a left-gravity entry survives the rewrite.
            local right_gravity = spec.right_gravity
            local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, buf, spec.ns, mark[1], { details = true })
            local details = ok and pos and pos[3] or nil
            if type(details) == "table" and details.right_gravity ~= nil then
                right_gravity = details.right_gravity == true
            end
            out[#out + 1] = {
                ns = spec.ns,
                id = mark[1],
                row = mark[2] - from_row,
                col = mark[3],
                right_gravity = right_gravity,
            }
        end
    end
    return out
end

--- Put captured anchors back at `from_row` + their relative row.
---@param buf integer
---@param from_row integer 0-based first row of the rewritten range
---@param anchors { ns: integer, id: integer, row: integer, col: integer, right_gravity: boolean }[]
local function restore_block_anchors(buf, from_row, anchors)
    for _, anchor in ipairs(anchors) do
        vim.api.nvim_buf_set_extmark(buf, anchor.ns, from_row + anchor.row, anchor.col, {
            id = anchor.id,
            right_gravity = anchor.right_gravity,
        })
    end
end

--- Re-render every tracked right-aligned block for the current history width.
---
--- A width change can change a block's row count (wrapping is width-dependent),
--- so each block's row is re-read from its own anchor right before the write:
--- Neovim shifts that anchor and every extmark of the content below it itself.
function History:_realign_user_blocks()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    if user_message_align() ~= "right" or not self:win() then
        -- No window to align against: `set_win` schedules a pass when the
        -- history is shown again, with a width that is real.
        return
    end
    local width = self:_history_width()
    local kept = {}
    for _, block in ipairs(self._user_blocks) do
        local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, self._buf, align_ns, block.anchor, {})
        local row = (ok and pos and pos[1]) or nil
        if row and row < vim.api.nvim_buf_line_count(self._buf) then
            if block.width ~= width then
                local lines, marks = build_user_block(block.spec, width)
                local last = math.min(row + block.line_count, vim.api.nvim_buf_line_count(self._buf))
                local anchors = capture_block_anchors(self._buf, row, last)
                self:_replace_lines(row, last, lines)
                restore_block_anchors(self._buf, row, anchors)
                self:_apply_user_marks(row, marks)
                block.width = width
                block.line_count = #lines
            end
            kept[#kept + 1] = block
        end
    end
    self._user_blocks = kept
end

---@param timestamp? number
function History:on_agent_start(timestamp)
    self:_finish_loop_stream(true)
    self:_seal_stream_text()
    vim.schedule(function()
        self:_pop_text_batch() -- land stragglers from the previous turn in order
        self:_drop_prose_tail()
        -- New assistant message: a thinking block from here on belongs to
        -- THIS message, never backfills the previous message's just-sealed
        -- run. Clear AFTER _pop_text_batch: the pop may seal the previous
        -- run (setting the pointer), and the clear must win.
        self._last_sealed_run = nil
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        local had_content = self._has_conversation_content
        self:_begin_conversation_content()
        self._agent_start_time = vim.uv.hrtime() / 1e9
        self._first_delta = true
        -- A new assistant message closes the previous one: `_agent_text_chunks`
        -- is reset below and no on_agent_end fires between two assistant
        -- messages of the same run, so hand its streamed text over here.
        self:_finish_agent_text(table.concat(self._agent_text_chunks or {}))
        self._agent_text_chunks = {}
        self._needs_separator = false
        self:_pick_spinner()
        -- Grouped mode labels the assistant once per turn. A later assistant
        -- message of the same turn renders no label row and no extra turn
        -- blank: it opens a label-less segment at its first content row.
        if self:_grouped() then
            if self._agent_label_rendered then
                self._pending_agent_segment = true
                self._agent_text_start_row = nil
                self._agent_start_time = vim.uv.hrtime() / 1e9
                return
            end
            self._agent_label_rendered = true
        end
        local tight = self:_caption_ends_content()
        local icon = sanitize_line(Config.options.labels.agent_response)
        local time = timestamp or (os.time() * 1000)
        local time_str = format_time(time)
        local time_sep = " "
        local label_line = icon .. time_sep .. time_str
        local turn_gap = (had_content and Config.options.turn_separator) and "" or nil
        if tight then
            turn_gap = nil
        end
        -- If the buffer already ends with a blank line (e.g. a thinking block's
        -- trailing margin, or a tool block's footer), skip one leading blank so
        -- we don't double up (#48).  tool_start / bash_start do the same check.
        local last_line = self:_content_end_row()
        local last_text = vim.api.nvim_buf_get_lines(self._buf, last_line, last_line + 1, false)[1] or ""
        local ends_blank = tight or last_text == ""
        -- End the label block exactly like a tool block's end (#48): one
        -- trailing blank + the breathing-line flag. A following text delta
        -- prepends a newline in _render_text_deltas, so one blank remains
        -- before the text; a following tool/bash/thinking block sees the
        -- blank last line and adds none of its own. Previously the label
        -- left two trailing blanks that only a text delta reused, so a
        -- block follower rendered a two-line gap under the label.
        self._needs_breathing_line = true
        local lines
        if turn_gap then
            lines = ends_blank and { "", label_line, "" } or { "", "", label_line, "" }
        else
            lines = ends_blank and { label_line, "" } or { "", label_line, "" }
        end
        local start = self:_append_lines(lines)
        local label_offset = turn_gap and (ends_blank and 1 or 2) or (ends_blank and 0 or 1)
        local label_row = start + label_offset
        self:_register_entry("assistant", label_row)
        local response_extmark_id = vim.api.nvim_buf_set_extmark(self._buf, ns, label_row, 0, {})
        if not self._current_turn_first_agent_response_extmark_id then
            self._current_turn_first_agent_response_extmark_id = response_extmark_id
        end
        self._current_turn_last_agent_response_extmark_id = response_extmark_id
        vim.api.nvim_buf_set_extmark(self._buf, ns, label_row, 0, {
            end_col = #icon,
            hl_group = "PiAgentResponseLabel",
        })
        local time_start = #icon + #time_sep
        vim.api.nvim_buf_set_extmark(self._buf, ns, label_row, time_start, {
            end_col = #label_line,
            hl_group = "PiMessageDateTime",
        })
        self._agent_text_start_row = label_row + 2
        self._segment_start_row = label_row + 2
    end)
end

---@param delta string
function History:_queue_text_delta(delta)
    -- Carry a trailing incomplete ANSI escape across delta boundaries before
    -- coalescing: a flush may land between the ESC and its final byte, and
    -- stripping the two halves separately would leak the parameter text.
    local pending = self._ansi_text_tail or ""
    local safe, tail = split_incomplete_ansi(pending .. delta)
    self._ansi_text_tail = tail
    if safe == "" then
        return
    end
    -- Accumulate and coalesce (see the flush machinery above); ordering with
    -- structural events is preserved by seal-at-dispatch / pop-in-callback.
    local batches = self._text_batches
    local open = batches[#batches]
    if not open then
        open = { deltas = {} }
        batches[#batches + 1] = open
    end
    open.deltas[#open.deltas + 1] = safe
    self:_ensure_stream_timer()
end

---@param delta string
function History:on_text_delta(delta)
    if self._loop_self_paced then
        local emitted = self:_filter_loop_stream_delta(delta)
        if emitted == "" then
            return
        end
        delta = emitted
    end
    self:_queue_text_delta(delta)
end

---@param done_verb? string
---@param opts? { force_completion?: boolean, stop_reason?: string, rate?: pi.TurnRateSummary, seal_run?: boolean }
function History:on_agent_end(done_verb, opts)
    self:_finish_loop_stream(true)
    -- An unterminated escape at the end of the turn is dropped, never carried
    -- into the next message.
    self._ansi_text_tail = ""
    self._ansi_helper_tail = ""
    self:_seal_stream_text()
    vim.schedule(function()
        self:_pop_text_batch() -- land the final streamed text before turn close
        self:_drop_prose_tail()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        -- Grouped render: the turn's run is closed before the completion line.
        -- `seal_run = false` (mid-turn replay assistant-message boundary) keeps
        -- the run open so it can merge with the next assistant message.
        if self:_grouped() and not (opts and opts.seal_run == false) then
            self:_run_seal()
        end
        -- Agent may stop mid-stream with an open fence. Recompute from the
        -- streamed agent text because chunks can split the ``` marker.
        local agent_text = table.concat(self._agent_text_chunks or {})
        -- Keep the source text of the message that just finished (the buffer
        -- only has it rendered). `_finish_agent_text` is a no-op for an empty
        -- reply, e.g. a turn that only made tool calls.
        self:_finish_agent_text(agent_text)
        if self:_agent_text_has_open_fence(agent_text) then
            self:_append_text("\n```")
        end
        self._agent_text_chunks = nil
        -- Render markdown tables in the agent response text.
        local table_start_row = self._agent_text_start_row
        if not table_start_row and self:_grouped() and self._segment_start_row then
            -- A grouped segment that was opened by a non-text block (thinking,
            -- tool, bash) has no text start row of its own; fall back to the
            -- segment start when the range still exists.
            local end_row = self:_content_end_row()
            if self._segment_start_row <= end_row then
                table_start_row = self._segment_start_row
            end
        end
        if table_start_row then
            local scan_end = self:_content_end_row()
            self:_render_tables(table_start_row, scan_end)
            self._agent_text_start_row = nil
        end
        -- Cleared before every early-out below: the next message of this turn
        -- opens a fresh segment.
        self._segment_start_row = nil
        self._pending_agent_segment = false
        if not self._agent_start_time then
            return
        end
        local elapsed = vim.uv.hrtime() / 1e9 - self._agent_start_time
        local secs = math.floor(elapsed)
        self._agent_start_time = nil
        local force_completion = opts and opts.force_completion == true
        -- Generation speed: measured client-side over the run's decode windows
        -- (see pi.turn_rate), rendered only when the numbers say something.
        -- Decided before the duration gate: a fast run whose stream lasted
        -- under a second still has a rate worth printing (`· <1s · 250 tok/s`),
        -- while a sub-second run with nothing to measure stays silent.
        local rate_text
        if opts and opts.rate and Config.options.turn_stats ~= false then
            rate_text = TurnRate.format(opts.rate.tokens, opts.rate.secs)
        end
        if secs < 1 and not force_completion and not rate_text then
            return
        end
        local verb = done_verb or "Completed"
        local duration
        if secs >= 60 then
            duration = math.floor(secs / 60) .. "m " .. (secs % 60) .. "s"
        elseif secs >= 1 then
            duration = secs .. "s"
        else
            duration = "<1s"
        end
        local parts = { force_completion and verb:lower() or duration }
        if rate_text then
            parts[#parts + 1] = rate_text
        end
        local suffix = "  · " .. table.concat(parts, " · ")
        -- Aborted/errored turns get a prominent highlight instead of the muted
        -- completion color, so the final state is easy to spot in the history.
        local stop_reason = opts and opts.stop_reason
        local completion_hl = "PiBusyTime"
        if stop_reason == "aborted" then
            completion_hl = "PiAborted"
        elseif stop_reason == "error" then
            completion_hl = "PiError"
        end
        -- Attach completion as virtual text on the last non-empty prose line
        local last_line_idx = self:_content_end_row()
        local last_text = vim.api.nvim_buf_get_lines(self._buf, last_line_idx, last_line_idx + 1, false)[1] or ""
        local win_width = self._win and vim.api.nvim_win_is_valid(self._win) and vim.api.nvim_win_get_width(self._win)
            or 80
        if last_text ~= "" and (#last_text + #suffix) < win_width then
            vim.api.nvim_buf_set_extmark(self._buf, ns, last_line_idx, #last_text, {
                virt_text = { { suffix, completion_hl } },
                virt_text_pos = "inline",
            })
        else
            -- Fallback: standalone line. It carries the rate too, so the figure
            -- does not depend on the last line having room for inline text.
            local text = verb .. " in " .. duration
            if rate_text then
                text = text .. " · " .. rate_text
            end
            local start = self:_append_lines({ "", text })
            vim.api.nvim_buf_set_extmark(self._buf, ns, start + 1, 0, {
                end_col = #text,
                hl_group = completion_hl,
            })
        end
    end)
end

---@return integer text-area width of the history window in columns (80 when not shown)
function History:_history_width()
    if self._win and vim.api.nvim_win_is_valid(self._win) then
        -- Exclude signcolumn/foldcolumn/number offsets (same pattern as the
        -- statusline's text_area_width): the rail lives in the text area.
        local info = vim.fn.getwininfo(self._win)
        if info and info[1] then
            return math.max(1, info[1].width - info[1].textoff)
        end
        return vim.api.nvim_win_get_width(self._win)
    end
    return 80
end

--- Render one loop lifecycle event as an in-place task card (UI-only, never
--- an entry). One card per loop: the first event appends the card, later
--- events replace the card's anchored rows in place, so a loop's lifecycle
--- (start, round start/end, max reached, stop, failure) only changes the
--- card's fields — the top-level row count never grows with events.
--- With a projected `view` (`pi.loop.view`) the card renders from the
--- unified projection; without one it degrades to the event's title /
--- iteration / lifecycle kind (the `message` text is never used as data).
---@param event table
---@param opts? { view?: pi.LoopView }
function History:add_loop_event(event, opts)
    if type(event) ~= "table" then
        return
    end
    local message = sanitize_line(event.message or "")
    if message == "" then
        return
    end
    local loop_id = type(event.loop_id) == "string" and event.loop_id or ""
    -- Dedupe per loop: two loops sharing a prompt (same message text) must
    -- each keep their own card.
    self._loop_event_seen = self._loop_event_seen or {}
    local seen_key = loop_id .. "\0" .. message
    if self._loop_event_seen[seen_key] then
        return
    end
    self._loop_event_seen[seen_key] = true
    local view = type(opts) == "table" and type(opts.view) == "table" and opts.view or nil

    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        self:_pop_text_batch()
        self:_drop_prose_tail()
        if self:_grouped() then
            self:_run_seal()
        end
        local had_content = self._has_conversation_content
        self:_begin_conversation_content()
        if not had_content and self._startup_block_line_count > 0 then
            local count = self._startup_block_line_count
            self:_with_modifiable(function()
                vim.api.nvim_buf_clear_namespace(self._buf, ns, 0, count)
                vim.api.nvim_buf_set_lines(self._buf, 0, count, false, {})
            end)
            self._startup_block_line_count = 0
        end

        if loop_id == "" or type(view) ~= "table" then
            local icon = event.severity == "error" and "✗" or event.severity == "warn" and "⚠" or "↻"
            local prefix = icon .. " "
            local prefix_w = vim.fn.strdisplaywidth(prefix)
            local body_w = math.max(1, self:_history_width() - 2 - prefix_w - 1)
            local chunks = Text.wrap(message, body_w)
            local lines = {} ---@type string[]
            local indent = string.rep(" ", prefix_w)
            for i, chunk in ipairs(chunks) do
                lines[#lines + 1] = (i == 1) and (prefix .. chunk) or (indent .. chunk)
            end
            local start = self:_append_lines(lines)
            for i, line in ipairs(lines) do
                vim.api.nvim_buf_set_extmark(self._buf, ns, start + i - 1, 0, {
                    end_col = #line,
                    hl_group = "PiLoopCardMuted",
                })
            end
        else
            self:_render_loop_card(event, view)
        end
        self:_maybe_scroll()
    end)
end

--- Wall-clock milliseconds, matching `pi.loop`'s default clock.
---@return integer
local function wall_ms()
    local uv = vim.uv or vim.loop
    if type(uv.gettimeofday) == "function" then
        local ok, sec, usec = pcall(uv.gettimeofday)
        if ok and type(sec) == "number" and type(usec) == "number" then
            return math.floor(sec * 1000 + usec / 1000)
        end
    end
    return math.floor(os.time() * 1000)
end

--- Build the card rows for one loop from its view (or the safe-degrade
--- fallback when no projection data exists) and place/update the card.
---@param event table
---@param view pi.LoopView? nil falls back to the event's lifecycle data
---@param expanded? boolean
---@return table|nil card Updated card record, or nil when rendering failed
function History:_render_loop_card(event, view, expanded)
    local loop_id = type(event) == "table" and type(event.loop_id) == "string" and event.loop_id or ""
    if loop_id == "" then
        return nil
    end
    local ok_card, LoopCard = pcall(require, "pi.ui.loop_card")
    if not ok_card or type(LoopCard) ~= "table" or type(LoopCard.render) ~= "function" then
        return nil
    end
    self._loop_cards = self._loop_cards or {}
    local card = self._loop_cards[loop_id]
    if expanded == nil and card then
        expanded = card.expanded == true
    end
    local ok_rows, rows = pcall(LoopCard.render, view, {
        now = wall_ms(),
        width = self:_history_width() - 2,
        expanded = expanded == true,
        event = event,
    })
    if not ok_rows or type(rows) ~= "table" or #rows == 0 then
        return nil
    end
    local lines = {}
    for i, row in ipairs(rows) do
        lines[i] = row.text
    end
    local signature = table.concat(lines, "\n")
    if card and card.signature == signature then
        card.expanded = expanded == true
        return card
    end
    local ok_apply, applied = pcall(self._apply_loop_card, self, card, lines, rows, signature, expanded == true)
    if not ok_apply or type(applied) ~= "table" then
        return nil
    end
    applied.view = type(view) == "table" and view or nil
    self._loop_cards[loop_id] = applied
    return applied
end

--- Resolve the buffer row a card currently starts at (0-based), or nil.
---
--- The anchor extmark is the fast path, but it is not trustworthy on its own:
--- a card rendered while the startup block is still present gets an anchor at
--- the pre-removal row, and later prose/tool rows above the card move the card
--- without moving the anchor's row number. A wrong anchor silently breaks the
--- cursor->card lookup (`<CR>`, `gL`), so any anchor that no longer sits on its
--- card's first line is re-located by scanning for that exact line (nearest to
--- the stale row first) and the anchor is moved back onto the card.
---@param card table? Card record from `self._loop_cards`
---@return integer? start 0-based first row of the card
function History:_loop_card_start(card)
    if type(card) ~= "table" or not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return nil
    end
    local first_line = card.first_line
    local row = nil
    if card.mark then
        local ok_pos, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, self._buf, ns, card.mark, {})
        if ok_pos and type(pos) == "table" and type(pos[1]) == "number" then
            row = pos[1]
        end
    end
    local function line_at(r)
        if type(r) ~= "number" or r < 0 then
            return nil
        end
        local ok, lines = pcall(vim.api.nvim_buf_get_lines, self._buf, r, r + 1, false)
        return ok and type(lines) == "table" and lines[1] or nil
    end
    if row and (first_line == nil or line_at(row) == first_line) then
        return row
    end
    if type(first_line) ~= "string" then
        return nil
    end
    local total = vim.api.nvim_buf_line_count(self._buf)
    local best = nil
    for r = 0, total - 1 do
        if line_at(r) == first_line then
            if not best or (row and math.abs(r - row) < math.abs(best - row)) then
                best = r
            end
            if not row then
                break
            end
        end
    end
    if best and card.mark then
        pcall(vim.api.nvim_buf_set_extmark, self._buf, ns, best, 0, { id = card.mark, right_gravity = false })
    end
    return best
end

--- Place one loop card in the buffer: replace the anchored rows in place
--- when the card exists, otherwise append it at the buffer end. The anchor
--- extmark (right-gravity off) travels with content inserted at its row, and
--- the first-line check re-locates an anchor that no longer sits on its card.
--- Other content and extmarks are untouched; a cursor below the card keeps
--- its row when the card grows or shrinks.
---@param card table? Existing card record (nil on the first render)
---@param lines string[]
---@param rows pi.LoopCardRow[]
---@param signature string Content signature of `lines`
---@param expanded boolean Expanded state persisted on the card
---@return table card
function History:_apply_loop_card(card, lines, rows, signature, expanded)
    local start = nil
    if card and card.mark and card.count then
        start = self:_loop_card_start(card)
    end
    local win, cursor = self._win, nil
    if win and vim.api.nvim_win_is_valid(win) then
        local ok_b, wbuf = pcall(vim.api.nvim_win_get_buf, win)
        if ok_b and wbuf == self._buf then
            local ok_c, c = pcall(vim.api.nvim_win_get_cursor, win)
            if ok_c and type(c) == "table" then
                cursor = c
            end
        else
            win = nil
        end
    else
        win = nil
    end
    local marks = {}
    if start and card then
        self:_with_pending_stripped(function()
            for _, m in ipairs(card.marks or {}) do
                pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, m)
            end
            vim.api.nvim_buf_set_lines(self._buf, start, start + card.count, false, lines)
        end)
        if win and cursor and cursor[1] - 1 >= start + card.count then
            local delta = #lines - card.count
            if delta ~= 0 then
                pcall(vim.api.nvim_win_set_cursor, win, { cursor[1] + delta, cursor[2] })
            end
        end
    else
        start = self:_append_lines(lines)
    end
    self:_with_modifiable(function()
        for i, row in ipairs(rows) do
            local line_row = start + i - 1
            for _, span in ipairs(row.spans or {}) do
                local id = vim.api.nvim_buf_set_extmark(self._buf, ns, line_row, span[1], {
                    end_col = span[2],
                    hl_group = span[3],
                })
                marks[#marks + 1] = id
            end
        end
    end)
    local anchor = card and card.mark or nil
    if not anchor then
        anchor = vim.api.nvim_buf_set_extmark(self._buf, ns, start, 0, { right_gravity = false })
    end
    return {
        mark = anchor,
        count = #lines,
        marks = marks,
        first_line = lines[1],
        signature = signature,
        expanded = expanded == true,
    }
end

--- Loop id of the card covering buffer row `row` (0-based), or nil.
---@param row integer?
---@return string|nil
function History:loop_card_loop_id_at(row)
    if type(row) ~= "number" or type(self._loop_cards) ~= "table" or not self._buf then
        return nil
    end
    for loop_id, card in pairs(self._loop_cards) do
        if type(card) == "table" and card.mark and card.count then
            local start = self:_loop_card_start(card)
            if start and row >= start and row < start + card.count then
                return loop_id
            end
        end
    end
    return nil
end

--- Expand or collapse the card of `loop_id` in place, keeping its position
--- and expanded state. `view` refreshes the card data (fresh projection);
--- nil falls back to the card's last rendered data.
---@param loop_id string
---@param view? pi.LoopView
---@return boolean toggled, boolean? expanded
function History:toggle_loop_card(loop_id, view)
    if type(loop_id) ~= "string" or loop_id == "" or type(self._loop_cards) ~= "table" then
        return false, nil
    end
    local card = self._loop_cards[loop_id]
    if type(card) ~= "table" then
        return false, nil
    end
    local expanded = card.expanded ~= true
    local event = { loop_id = loop_id }
    if type(view) ~= "table" then
        view = card.view
    end
    local ok, applied = pcall(self._render_loop_card, self, event, view, expanded)
    if not ok or type(applied) ~= "table" then
        return false, nil
    end
    return true, expanded
end

---@param error_message string
---@param opts? pi.ChatErrorOpts
function History:on_error(error_message, opts)
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        self:_pop_text_batch()
        self:_drop_prose_tail()
        -- Grouped render: an error/system block ends the open run.
        if self:_grouped() then
            self:_run_seal()
        end
        local notice = opts ~= nil and opts.notice == true
        local icon = sanitize_line(notice and Config.options.labels.compaction or Config.options.labels.error)
        local hl_group = notice and "PiCompactionHint" or "PiError"
        local prefix_w = vim.fn.strdisplaywidth(icon) + 1
        local indent = string.rep(" ", prefix_w)
        -- Hard-wrap to the window width so every screen line is a buffer
        -- line: a soft-wrapped continuation would lose the rail/indent and
        -- start at column 0, breaking the block apart. The -1 leaves headroom
        -- for terminal fonts that render PUA glyphs a cell wider than
        -- utf8proc reports (see the _set_thinking_preview note).
        local body_w = math.max(16, self:_history_width() - 2 - prefix_w - 1)
        local error_lines = {}
        for i, raw in ipairs(vim.split(error_message, "\n", { plain = true })) do
            for j, chunk in ipairs(Text.wrap(sanitize_line(raw), body_w)) do
                error_lines[#error_lines + 1] = (i == 1 and j == 1) and (icon .. " " .. chunk) or (indent .. chunk)
            end
        end

        local lines = {}
        if opts and opts.pad_top then
            lines[#lines + 1] = ""
        end
        local first_error_row = #lines + 1
        for _, line in ipairs(error_lines) do
            lines[#lines + 1] = line
        end
        if opts and opts.pad_bottom then
            lines[#lines + 1] = ""
        end

        local start = self:_append_lines(lines)
        for i, line in ipairs(error_lines) do
            local row = start + first_error_row + i - 2
            vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
                end_col = #line,
                hl_group = hl_group,
            })
            if not notice then
                -- Error alarm rail
                vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
                    virt_text = { { "▌ ", "PiErrorRail" } },
                    virt_text_pos = "inline",
                    hl_mode = "replace",
                })
            end
        end
        self:_maybe_scroll()
    end)
end

---@param error_message string
---@param timestamp integer
---@param opts? pi.ChatErrorOpts
function History:_append_system_error_block(error_message, timestamp, opts)
    if self:_grouped() then
        self:_run_seal()
    end
    local icon = sanitize_line(Config.options.labels.system_error)
    local time_str = format_time(timestamp)
    local time_sep = " "
    local label_line = icon .. time_sep .. time_str
    -- Hard-wrap (see on_error): soft-wrapped continuations would lose the rail.
    local body_w = math.max(16, self:_history_width() - 2 - 1)
    local error_lines = {}
    for _, raw in ipairs(vim.split(error_message, "\n", { plain = true })) do
        for _, chunk in ipairs(Text.wrap(sanitize_line(raw), body_w)) do
            error_lines[#error_lines + 1] = chunk
        end
    end

    local lines = {}
    if opts and opts.pad_top then
        lines[#lines + 1] = ""
    end
    local label_row_offset = #lines
    lines[#lines + 1] = label_line
    for _, line in ipairs(error_lines) do
        lines[#lines + 1] = line
    end
    if opts and opts.pad_bottom then
        lines[#lines + 1] = ""
    end

    local start = self:_append_lines(lines)
    local label_row = start + label_row_offset
    vim.api.nvim_buf_set_extmark(self._buf, ns, label_row, 0, {
        end_col = #icon,
        hl_group = "PiSystemErrorIcon",
        priority = STARTUP_HL_PRIORITY,
    })
    local time_start = #icon + #time_sep
    vim.api.nvim_buf_set_extmark(self._buf, ns, label_row, time_start, {
        end_col = #label_line,
        hl_group = "PiMessageDateTime",
        priority = STARTUP_HL_PRIORITY,
    })
    for i, line in ipairs(error_lines) do
        local row = label_row + i
        vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
            end_col = #line,
            hl_group = "PiStartupError",
            priority = STARTUP_HL_PRIORITY,
        })
        -- Error alarm rail on body lines (not the pill label line)
        vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
            virt_text = { { "▌ ", "PiErrorRail" } },
            virt_text_pos = "inline",
            hl_mode = "replace",
            priority = STARTUP_HL_PRIORITY,
        })
    end
    self:_maybe_scroll()
end

---@param sections table[]
---@return pi.StartupSection[]
function History:_normalize_startup_sections(sections)
    local normalized = {} ---@type pi.StartupSection[]
    for _, section in ipairs(sections or {}) do
        local header = section.header or section.title
        local items = section.items or section.lines or {}
        if type(header) == "string" and type(items) == "table" then
            local normalized_items = {} ---@type string[]
            for _, item in ipairs(items) do
                if type(item) == "string" then
                    normalized_items[#normalized_items + 1] = sanitize_line(item)
                end
            end
            if #normalized_items > 0 then
                normalized[#normalized + 1] = {
                    header = sanitize_line(header),
                    items = normalized_items,
                    hl = section.hl,
                }
            end
        end
    end
    return normalized
end

function History:_begin_conversation_content()
    if self._has_conversation_content then
        return
    end
    self._has_conversation_content = true
    self:clear_placeholder()
end

--- Build the compact (collapsed) startup block: one summary row.
---@return string[], pi.HighlightMark[]
function History:_build_compact_startup()
    local lines = {} ---@type string[]
    local marks = {} ---@type pi.HighlightMark[]

    -- Build summary from known categories; count startup announcement sections separately.
    local known_headers = { ["[Skills]"] = "skills", ["[Prompts]"] = "prompts", ["[Extensions]"] = "extensions" }
    local parts = {} ---@type string[]
    local announcement_count = 0
    for _, section in ipairs(self._startup_sections) do
        local label = known_headers[section.header]
        if label then
            parts[#parts + 1] = #section.items .. " " .. label
        else
            announcement_count = announcement_count + 1
        end
    end
    if announcement_count > 0 then
        parts[#parts + 1] = announcement_count
            .. " extension"
            .. (announcement_count > 1 and "s" or "")
            .. " reported startup info"
    end
    local summary = Tools.GLYPHS.FOLD_CLOSE .. "Loaded resources: " .. table.concat(parts, ", ")
    lines[#lines + 1] = summary
    marks[#marks + 1] = { row = #lines - 1, col_start = 0, col_end = #summary, hl = "PiStartupDetail" }

    return lines, marks
end

--- Build the expanded startup block: fold row + full section listing.
---@return string[], pi.HighlightMark[]
function History:_build_expanded_startup()
    local lines = {} ---@type string[]
    local marks = {} ---@type pi.HighlightMark[]

    local intro = Tools.GLYPHS.FOLD_OPEN .. "Loaded resources:"
    lines[#lines + 1] = intro
    marks[#marks + 1] = { row = #lines - 1, col_start = 0, col_end = #intro, hl = "PiStartupDetail" }

    for _, section in ipairs(self._startup_sections) do
        lines[#lines + 1] = ""
        local header_line = "     " .. sanitize_line(section.header)
        lines[#lines + 1] = header_line
        marks[#marks + 1] = { row = #lines - 1, col_start = 0, col_end = #header_line, hl = "PiStartupDetail" }
        for _, item in ipairs(section.items) do
            local item_line = "     " .. sanitize_line(item)
            lines[#lines + 1] = item_line
            marks[#marks + 1] = { row = #lines - 1, col_start = 0, col_end = #item_line, hl = "PiStartupDetail" }
        end
    end

    return lines, marks
end

--- Build error lines/marks for startup errors.
---@param base_row integer row offset for marks
---@return string[], pi.HighlightMark[]
function History:_build_startup_error_lines(base_row)
    local lines = {} ---@type string[]
    local marks = {} ---@type pi.HighlightMark[]
    for _, entry in ipairs(self._startup_errors) do
        if base_row + #lines > 0 then
            lines[#lines + 1] = ""
        end
        local icon = sanitize_line(Config.options.labels.system_error)
        local time_str = format_time(entry.timestamp)
        local time_sep = " "
        local label_line = icon .. time_sep .. time_str
        lines[#lines + 1] = label_line
        marks[#marks + 1] = {
            row = base_row + #lines - 1,
            col_start = 0,
            col_end = #icon,
            hl = "PiSystemErrorIcon",
        }
        marks[#marks + 1] = {
            row = base_row + #lines - 1,
            col_start = #icon + #time_sep,
            col_end = #label_line,
            hl = "PiMessageDateTime",
        }
        -- Hard-wrap (see on_error): keeps long stderr lines inside the panel.
        local body_w = math.max(16, self:_history_width() - 2)
        for _, raw in ipairs(vim.split(entry.message, "\n", { plain = true })) do
            for _, line in ipairs(Text.wrap(sanitize_line(raw), body_w)) do
                lines[#lines + 1] = line
                marks[#marks + 1] = {
                    row = base_row + #lines - 1,
                    col_start = 0,
                    col_end = #line,
                    hl = "PiStartupError",
                }
            end
        end
    end
    return lines, marks
end

--- Write lines and highlight marks into the buffer, replacing the startup block region.
---@param lines string[]
---@param marks pi.HighlightMark[]
---@param scroll_to_bottom boolean
function History:_apply_startup_block(lines, marks, scroll_to_bottom)
    local start_row = 0
    local old_count = self._startup_block_line_count
    if old_count > 0 then
        vim.api.nvim_buf_clear_namespace(self._buf, ns, start_row, start_row + old_count)
    end
    self:_with_modifiable(function()
        if #lines == 0 then
            if old_count == 0 then
                return
            end
            local line_count = vim.api.nvim_buf_line_count(self._buf)
            if start_row == 0 and line_count == old_count then
                vim.api.nvim_buf_set_lines(self._buf, 0, old_count, false, { "" })
            else
                vim.api.nvim_buf_set_lines(self._buf, start_row, start_row + old_count, false, {})
            end
            return
        end

        if old_count > 0 then
            vim.api.nvim_buf_set_lines(self._buf, start_row, start_row + old_count, false, lines)
            return
        end

        local line_count = vim.api.nvim_buf_line_count(self._buf)
        local first = vim.api.nvim_buf_get_lines(self._buf, 0, 1, false)[1]
        if start_row == 0 and line_count == 1 and first == "" then
            vim.api.nvim_buf_set_lines(self._buf, 0, 1, false, lines)
        else
            vim.api.nvim_buf_set_lines(self._buf, start_row, start_row, false, lines)
        end
    end)

    self._startup_block_line_count = #lines
    for _, mark in ipairs(marks) do
        vim.api.nvim_buf_set_extmark(self._buf, ns, start_row + mark.row, mark.col_start, {
            end_col = mark.col_end,
            hl_group = mark.hl,
            priority = STARTUP_HL_PRIORITY,
        })
    end
    self:_update_status_extmark()
    if scroll_to_bottom then
        self:_scroll_to_bottom()
    end
end

function History:_render_startup_block(scroll_to_bottom)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    if self:_grouped() then
        self:_run_seal()
    end

    -- Build and cache both views. Compact/expanded only differ when sections exist.
    if #self._startup_sections > 0 then
        self._startup_block_compact_lines, self._startup_block_compact_marks = self:_build_compact_startup()
        self._startup_block_expanded_lines, self._startup_block_expanded_marks = self:_build_expanded_startup()
    else
        self._startup_block_compact_lines = nil
        self._startup_block_compact_marks = nil
        self._startup_block_expanded_lines = nil
        self._startup_block_expanded_marks = nil
    end

    -- Pick active view.
    local lines, marks
    if self._startup_block_expanded and self._startup_block_expanded_lines then
        lines = vim.deepcopy(self._startup_block_expanded_lines)
        marks = vim.deepcopy(self._startup_block_expanded_marks)
    elseif self._startup_block_compact_lines then
        lines = vim.deepcopy(self._startup_block_compact_lines)
        marks = vim.deepcopy(self._startup_block_compact_marks)
    elseif not self._startup_loaded then
        -- Still waiting for startup data — show only the loading row.
        local loading = "     Loading resources…"
        lines = { loading }
        marks = { { row = 0, col_start = 0, col_end = #loading, hl = "PiStartupHint" } }
    else
        lines, marks = {}, {}
    end

    -- Append startup errors after the startup block.
    if #self._startup_errors > 0 then
        local err_lines, err_marks = self:_build_startup_error_lines(#lines)
        vim.list_extend(lines, err_lines)
        vim.list_extend(marks, err_marks)
    end

    self:_apply_startup_block(lines, marks, scroll_to_bottom)
end

--- Toggle the startup block between compact and expanded.
--- With check_cursor=true (default), only toggles if the cursor is on the block.
--- With check_cursor=false, toggles unconditionally (for commands).
---@param check_cursor? boolean default true
---@return boolean toggled true if the block was toggled
function History:toggle_startup_block(check_cursor)
    if not self._startup_block_compact_lines or not self._startup_block_expanded_lines then
        return false
    end
    if check_cursor ~= false then
        local win = self:win()
        if not win then
            return false
        end
        local cursor_row = vim.api.nvim_win_get_cursor(win)[1] - 1 -- 0-indexed
        local end_row = self._startup_block_line_count
        if cursor_row >= end_row then
            return false
        end
    end
    return self:_set_startup_block_expanded(not self._startup_block_expanded)
end

---@param expanded boolean
---@return boolean changed
function History:_set_startup_block_expanded(expanded)
    if self._startup_block_expanded == expanded then
        return false
    end
    self._startup_block_expanded = expanded
    if self._startup_block_compact_lines and self._startup_block_expanded_lines then
        self:_render_startup_block(false)
    end
    return true
end

--- Compact wall time for the compaction header: `12s`, `1m 03s`. Sub-second
--- compactions get no segment at all — a 300 ms summary is not worth the noise.
---@param ms number?
---@return string?
local function format_compaction_duration(ms)
    if type(ms) ~= "number" or ms < 1000 then
        return nil
    end
    local secs = math.floor(ms / 1000)
    if secs >= 60 then
        return string.format("%dm %02ds", math.floor(secs / 60), secs % 60)
    end
    return string.format("%ds", secs)
end

--- Collapse an error message to one line of at most 120 characters, so a
--- multi-line provider error (HTML body, stack trace) cannot flood the block.
---@param message string
---@return string
local function flatten_compaction_error(message)
    local text = vim.trim((tostring(message):gsub("%s+", " ")))
    if vim.fn.strchars(text) > 120 then
        text = vim.fn.strcharpart(text, 0, 117) .. "..."
    end
    return text
end

--- `summary: 8.2k in / 1.1k out · $0.003` — every segment optional, because pi
--- omits parts of `usage` depending on the provider.
---@param usage table
---@return string?
local function format_summary_usage(usage)
    local parts = {} ---@type string[]
    if type(usage.input) == "number" then
        parts[#parts + 1] = Stats.format_tokens(usage.input) .. " in"
    end
    if type(usage.output) == "number" then
        parts[#parts + 1] = Stats.format_tokens(usage.output) .. " out"
    end
    local text = table.concat(parts, " / ")
    local cost = type(usage.cost) == "table" and usage.cost.total or nil
    if type(cost) == "number" then
        local amount = string.format("$%.3f", cost)
        text = text == "" and amount or (text .. " · " .. amount)
    end
    if text == "" then
        return nil
    end
    return "summary: " .. text
end

--- Header row of a compaction block (row 1; row 0 is the blank margin).
---
--- Without a record this is exactly the line older sessions always rendered.
--- With one it reports what pi did: the tokens released, why, and how long it
--- took. `tokens_after` comes from pi's heuristic estimate, hence `(est.)`.
---@param block pi.CompactionBlock
---@return string
local function build_compaction_header(block)
    local fold = block.expanded and Tools.GLYPHS.FOLD_OPEN or Tools.GLYPHS.FOLD_CLOSE
    local icon = sanitize_line(Config.options.labels.compaction)
    local segments = { "compacted" } ---@type string[]
    local meta = block.meta
    if not meta then
        segments[#segments + 1] = format_number(block.tokens_before) .. " tokens"
    else
        if type(meta.tokens_after) == "number" then
            local text = Stats.format_tokens(block.tokens_before) .. " → " .. Stats.format_tokens(meta.tokens_after)
            if meta.estimated then
                text = text .. " (est.)"
            end
            segments[#segments + 1] = text
        else
            segments[#segments + 1] = Stats.format_tokens(block.tokens_before) .. " tokens"
        end
        if type(meta.reason) == "string" and meta.reason ~= "" then
            segments[#segments + 1] = meta.reason
        end
        local duration = format_compaction_duration(meta.duration_ms)
        if duration then
            segments[#segments + 1] = duration
        end
    end
    return fold .. icon .. " " .. table.concat(segments, " · ")
end

---@class pi.CompactionMetaRow
---@field text string row text without the two-space indent
---@field hl string highlight group for the whole row

--- Metadata rows of the expanded block, in report order. Rows that report a
--- failure (retry / abort / error) are warnings, the rest are de-emphasised.
---@param meta pi.CompactionRecord
---@return pi.CompactionMetaRow[]
local function build_compaction_meta_rows(meta)
    local rows = {} ---@type pi.CompactionMetaRow[]
    if type(meta.read_files) == "number" or type(meta.modified_files) == "number" then
        local text = string.format("files: %d read · %d modified", meta.read_files or 0, meta.modified_files or 0)
        local omitted = (meta.read_files_omitted or 0) + (meta.modified_files_omitted or 0)
        if omitted > 0 then
            text = text .. string.format(" · %d omitted", omitted)
        end
        rows[#rows + 1] = { text = text, hl = "PiCompactionMeta" }
    end
    if type(meta.usage) == "table" then
        local usage = format_summary_usage(meta.usage)
        if usage then
            rows[#rows + 1] = { text = usage, hl = "PiCompactionMeta" }
        end
    end
    if meta.will_retry then
        rows[#rows + 1] = { text = "will retry after compaction", hl = "PiCompactionWarn" }
    end
    if meta.aborted then
        rows[#rows + 1] = { text = "aborted", hl = "PiCompactionWarn" }
    end
    if type(meta.error) == "string" and vim.trim(meta.error) ~= "" then
        rows[#rows + 1] = { text = "error: " .. flatten_compaction_error(meta.error), hl = "PiCompactionWarn" }
    end
    return rows
end

---@param block pi.CompactionBlock
---@return string[], pi.HighlightMark[]
function History:_build_compaction_lines(block)
    local header = sanitize_line(build_compaction_header(block))
    local lines = { "", header } ---@type string[]
    local marks = {
        { row = 1, col_start = 0, col_end = #header, hl = "PiCompactionText" },
    } ---@type pi.HighlightMark[]

    if block.expanded then
        local summary_lines = vim.split(block.summary or "", "\n", { plain = true })
        for _, raw in ipairs(summary_lines) do
            local line = "  " .. sanitize_line(raw)
            lines[#lines + 1] = line
            marks[#marks + 1] = { row = #lines - 1, col_start = 0, col_end = #line, hl = "PiCompactionText" }
        end
        if block.meta then
            local rows = build_compaction_meta_rows(block.meta)
            if #rows > 0 then
                lines[#lines + 1] = ""
                for _, row in ipairs(rows) do
                    local line = "  " .. sanitize_line(row.text)
                    lines[#lines + 1] = line
                    marks[#marks + 1] = {
                        row = #lines - 1,
                        col_start = 0,
                        col_end = #line,
                        hl = row.hl,
                    }
                end
            end
        end
    end

    return lines, marks
end

---@param start_row integer
---@param marks pi.HighlightMark[]
function History:_apply_compaction_marks(start_row, marks)
    for _, mark in ipairs(marks) do
        vim.api.nvim_buf_set_extmark(self._buf, ns, start_row + mark.row, mark.col_start, {
            end_col = mark.col_end,
            hl_group = mark.hl,
            priority = STARTUP_HL_PRIORITY,
        })
    end
end

---@param block pi.CompactionBlock
function History:_replace_compaction_block(block)
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.anchor, {})
    local start_row = pos[1]
    if not start_row then
        return
    end

    local lines, marks = self:_build_compaction_lines(block)
    vim.api.nvim_buf_clear_namespace(self._buf, ns, start_row, start_row + block.line_count)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, start_row, start_row + block.line_count, false, lines)
    end)
    block.line_count = #lines
    block.anchor = vim.api.nvim_buf_set_extmark(self._buf, ns, start_row, 0, {})
    self:_apply_compaction_marks(start_row, marks)
    self:_update_status_extmark()
    self:_maybe_scroll()
end

---@param summary string
---@param tokens_before integer
---@param meta? pi.CompactionRecord
function History:_append_compaction_summary(summary, tokens_before, meta)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    if self:_grouped() then
        self:_run_seal()
    end
    self:_begin_conversation_content()
    local block = {
        summary = summary,
        tokens_before = tokens_before,
        anchor = 0,
        line_count = 0,
        expanded = self._blocks_expanded,
        meta = meta,
    }
    local lines, marks = self:_build_compaction_lines(block)
    local start = self:_append_lines(lines)
    block.anchor = vim.api.nvim_buf_set_extmark(self._buf, ns, start, 0, {})
    block.line_count = #lines
    self._compaction_blocks[#self._compaction_blocks + 1] = block
    self:_apply_compaction_marks(start, marks)
    self:_scroll_to_bottom()
end

---@param summary string
---@param tokens_before integer
---@param meta? pi.CompactionRecord
function History:append_compaction_summary(summary, tokens_before, meta)
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        self:_pop_text_batch()
        self:_drop_prose_tail()
        self:_append_compaction_summary(summary, tokens_before, meta)
    end)
end

---@param block pi.CompactionBlock
---@param expanded boolean
---@return boolean changed
function History:_set_compaction_block_expanded(block, expanded)
    if block.expanded == expanded then
        return false
    end
    block.expanded = expanded
    self:_replace_compaction_block(block)
    return true
end

---@return boolean toggled
function History:toggle_compaction_block()
    local win = self:win()
    if not win then
        return false
    end
    local cursor_row = vim.api.nvim_win_get_cursor(win)[1] - 1
    for _, block in ipairs(self._compaction_blocks) do
        local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.anchor, {})
        local start_row = pos[1]
        if start_row and cursor_row >= start_row and cursor_row < start_row + block.line_count then
            return self:_set_compaction_block_expanded(block, not block.expanded)
        end
    end
    return false
end

--- Every compaction block in render order. The block tables are live (a panel
--- reading `expanded` / `meta` sees the current state), so treat them as
--- read-only rather than as a snapshot.
---@return pi.CompactionBlock[]
function History:compaction_blocks()
    return self._compaction_blocks
end

--- The block a replayed compaction belongs to: pi replays a compaction summary
--- with only `summary` + `tokensBefore`, so those two identify it.
---@param summary string
---@param tokens_before integer
---@return pi.CompactionBlock?
function History:find_compaction_block(summary, tokens_before)
    for _, block in ipairs(self._compaction_blocks) do
        if block.summary == summary and block.tokens_before == tokens_before then
            return block
        end
    end
    return nil
end

--- Scroll the history window to a compaction block's header (the row below the
--- blank margin), the same way a turn jump moves the cursor. Never steals
--- focus: `_jump_to_row` only calls the window, so the caller keeps its window.
---@param summary string
---@param tokens_before integer
---@return boolean jumped false when the block is unknown or its anchor is dead
function History:jump_to_compaction(summary, tokens_before)
    local block = self:find_compaction_block(summary, tokens_before)
    if not block or not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return false
    end
    if not self:win() then
        return false
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.anchor, {})
    local start_row = pos[1]
    if not start_row then
        return false
    end
    -- The anchor sits on the block's blank margin row; land on the header row
    -- below it, so a jump shows the summary's header, not an empty line.
    self:_jump_to_row(start_row + 1)
    return true
end

---@param error_message string
---@param opts? pi.ChatErrorOpts
function History:on_system_error(error_message, opts)
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        self:_pop_text_batch()
        self:_drop_prose_tail()
        local timestamp = now_ms()
        if self:_grouped() then
            self:_run_seal()
        end
        if not self._has_conversation_content then
            self._startup_errors[#self._startup_errors + 1] = {
                message = error_message,
                timestamp = timestamp,
            }
            if self._placeholder_mode == "loading" then
                self:clear_placeholder()
            end
            self:_render_startup_block(true)
            return
        end
        self:_append_system_error_block(error_message, timestamp, opts)
    end)
end

--- Render the welcome header with "Loading resources…" hint.
--- Used on initial chat show to provide feedback while startup data is being fetched.
function History:show_loading_startup()
    self:_render_startup_block(false)
end

---@param opts { sections: pi.StartupSection[], errors?: pi.SystemErrorEntry[] }
function History:show_startup_block(opts)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    self._startup_sections = self:_normalize_startup_sections(opts.sections)
    self._startup_loaded = true
    self._startup_errors = vim.deepcopy(opts.errors or {})
    if #self._startup_sections > 0 then
        self._startup_timestamp = self._startup_timestamp or now_ms()
    else
        self._startup_timestamp = nil
    end
    if not self._has_conversation_content and self._placeholder_mode == "loading" then
        self:clear_placeholder()
    end
    self:_render_startup_block(#self._startup_errors > 0 and not self._has_conversation_content)
end

--- Render a custom block inline in the history.
--- Each line is an array of chunks: { {text, hl?}, ... }.
---@param block pi.CustomBlock
function History:append_custom_block(block)
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        self:_pop_text_batch()
        self:_drop_prose_tail()
        if self:_grouped() then
            self:_run_seal()
        end
        if not block.content or #block.content == 0 then
            return
        end
        for _, line_chunks in ipairs(block.content) do
            -- Build the plain text for the buffer line
            local parts = {} ---@type string[]
            for _, chunk in ipairs(line_chunks) do
                parts[#parts + 1] = sanitize_line(chunk[1] or "")
            end
            local text = table.concat(parts)
            local row = self:_append_lines({ text })

            -- Apply chunk highlights
            local col = 0
            for _, chunk in ipairs(line_chunks) do
                local chunk_text = sanitize_line(chunk[1] or "")
                local hl = chunk[2]
                if hl and #chunk_text > 0 then
                    vim.api.nvim_buf_set_extmark(self._buf, ns, row, col, {
                        end_col = col + #chunk_text,
                        hl_group = hl,
                    })
                end
                col = col + #chunk_text
            end
        end
    end)
end

--- Append ONE dim system-note line to the history.
---
--- `chunks` describes that single line as `{text, hl}` pairs, highlighted
--- exactly like a custom block's line. Unlike `append_custom_block` this must
--- not assume the conversation has started: a background-task note can be the
--- very FIRST content in a fresh history (the extension's startup orphan
--- summary), so the note finalizes the placeholder itself.
---
--- `opts.gap_above` prepends exactly one blank line when the history already
--- has content and its last content line is non-blank (never a second blank and
--- never on an empty history). `opts.tight_below` records the note row as the
--- tight caption (`_caption`) the next leading-blank decision may glue to; the
--- goal-turn note renders as a caption glued to the assistant turn, and later
--- content that pushes the caption away ends the effect on its own.
---@param chunks table[] list of `{text, hl?}` pairs for one line
---@param opts? { gap_above?: boolean, tight_below?: boolean }
function History:append_system_note(chunks, opts)
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        self:_pop_text_batch()
        self:_drop_prose_tail()
        if not chunks or #chunks == 0 then
            return
        end
        if self:_grouped() then
            self:_run_seal()
        end
        local had_content = self._has_conversation_content
        -- No-op once the history has conversation content; on an empty history
        -- it marks the first content and drops the loading placeholder.
        self:_begin_conversation_content()

        local parts = {} ---@type string[]
        for _, chunk in ipairs(chunks) do
            parts[#parts + 1] = sanitize_line(chunk[1] or "")
        end
        local text = table.concat(parts)
        local lines = { text }
        if opts and opts.gap_above == true and had_content then
            local last_row = self:_content_end_row()
            local last_text = vim.api.nvim_buf_get_lines(self._buf, last_row, last_row + 1, false)[1] or ""
            if last_text ~= "" then
                lines = { "", text }
            end
        end
        local start = self:_append_lines(lines)
        local row = lines[1] == "" and start + 1 or start

        local col = 0
        for _, chunk in ipairs(chunks) do
            local chunk_text = sanitize_line(chunk[1] or "")
            local hl = chunk[2]
            if hl and #chunk_text > 0 then
                vim.api.nvim_buf_set_extmark(self._buf, ns, row, col, {
                    end_col = col + #chunk_text,
                    hl_group = hl,
                })
            end
            col = col + #chunk_text
        end
        if opts and opts.tight_below == true then
            local id = vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {})
            self._caption = { id = id, text = text }
        end
    end)
end

---@param tool_name string
---@param tool_call_id string
---@param tool_input? table
---@param opts? { replay?: boolean, started_at?: number }
function History:on_tool_start(tool_name, tool_call_id, tool_input, opts)
    local replay = opts ~= nil and opts.replay == true
    local started_at = opts and opts.started_at
    if type(tool_call_id) == "string" then
        -- Set synchronously so live updates for this tool accumulate before
        -- this scheduled callback creates the block.
        self._tool_start_pending[tool_call_id] = true
    end
    -- Emission sequence taken at dispatch time: `tool_execution_start` arrival
    -- order is the row order (I2). Callback order and completion order never
    -- move a row.
    local seq = self:_next_tool_seq()
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        self:_pop_text_batch() -- land pending text before the block
        self:_drop_prose_tail()
        if type(tool_call_id) == "string" then
            self._tool_start_pending[tool_call_id] = nil
        end
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        -- Grouped render: breaker tools render standalone (sealing whatever run
        -- was open); every other tool joins the open run.
        local run ---@type pi.HistoryRun?
        local member ---@type pi.HistoryRunMember?
        if self:_grouped() then
            if is_run_breaker(tool_name) then
                self:_run_seal()
            else
                if replay then
                    run = self:_run_open({ replay = true })
                else
                    run = self:_run_open()
                end
                member = {
                    type = "tool",
                    name = tool_name,
                    input = tool_input,
                    id = type(tool_call_id) == "string" and tool_call_id or nil,
                    seq = seq,
                    run = run,
                }
                if replay then
                    member.started_at = started_at
                end
                run.members[#run.members + 1] = member
                run.steps = run.steps + 1
                run.tool_names[#run.tool_names + 1] = tool_name
                -- Live state for the activity row: this call is executing
                -- until its matching end arrives. The display name and the
                -- core-parameter detail come from the shared tool helpers, so
                -- live, replayed and expanded views share one vocabulary.
                if not replay and type(tool_call_id) == "string" then
                    run.active_tools[tool_call_id] = make_active_tool(tool_name, tool_input, seq, self._cwd)
                end
                if replay then
                    if run.replay then
                        self:_run_note_replay_timing(run, started_at, nil)
                    end
                elseif not run.replay then
                    run.t0 = run.t0 or (vim.uv.hrtime() / 1e9)
                end
            end
        end
        local function render()
            self:_render_tool_start(tool_name, tool_call_id, tool_input, seq)
        end
        if run then
            self:_with_run(run, render)
            local block = type(tool_call_id) == "string" and self._tool_blocks[tool_call_id] or nil
            if not block and type(tool_call_id) == "string" and self:_run_defers_render(run) then
                -- Deferred member: keep a record-only block so live state queries
                -- (statusline counts, `block.run`, finish guards) see the call;
                -- the rendered block + extmarks replace it on materialization.
                ---@diagnostic disable-next-line: missing-fields
                block = {
                    tool_name = tool_name,
                    seq = seq,
                    tool_input = tool_input,
                    inline = Tools.is_inline(Tools.get_renderer(tool_name), tool_input),
                    finished = false,
                    expanded = true,
                    run = run,
                    run_member = member,
                }
                self._tool_blocks[tool_call_id] = block
                self:_sync_status_tools()
                self:_sync_spinner_timer()
            end
            if block then
                block.run = run
                block.run_member = member
            end
        else
            render()
        end
    end)
end

--- Whether the last content row is an inline tool row.
---
--- Gap decisions read the row, not the last event: with concurrent blocks the
--- previously-emitted inline row can be buried under another block's rows, and
--- an event flag would then be describing a row that is no longer adjacent.
---@return boolean
function History:_last_row_is_inline_tool()
    local row = self:_content_end_row()
    for _, block in pairs(self._tool_blocks) do
        if block.inline and block.icon_extmark then
            local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.icon_extmark, {})
            if pos and pos[1] == row then
                return true
            end
        end
    end
    return false
end

--- Render a tool block at the buffer end (header row, body, block registration).
---
--- The synchronous half of `on_tool_start`, also used by `on_tool_end` to
--- synthesize a minimal block for a tool call whose start was never seen (Q3).
---@param tool_name string
---@param tool_call_id string
---@param tool_input? table
---@param seq integer emission sequence of this block
---@param defer_tools_sync? boolean skip the busy-model update until the caller finishes a synthesized end
function History:_render_tool_start(tool_name, tool_call_id, tool_input, seq, defer_tools_sync)
    self:_drop_prose_tail()
    self:_begin_conversation_content()
    self._needs_separator = false
    self._needs_breathing_line = false
    local tight = self:_caption_ends_content()
    local icon = Tools.get_tool_icon(tool_name)
    local renderer = Tools.get_renderer(tool_name)
    local use_inline = Tools.is_inline(renderer, tool_input)
    local display_name = Tools.flatten_line(Tools.tool_display_name(tool_name, tool_input))

    -- Inline tools render as a single line: indent + icon + display_name + detail
    if use_inline then
        local detail = renderer.inline_text and renderer.inline_text(self, tool_input) or nil
        detail = detail and Tools.flatten_line(detail) or nil
        local indent = Tools.GLYPHS.INDENT
        local line = indent .. icon .. " " .. display_name .. (detail and ("  " .. detail) or "")

        -- Skip blank line between consecutive inline tools
        local need_gap = not self:_last_row_is_inline_tool()
        local last_line = self:_content_end_row()
        local cur = vim.api.nvim_buf_get_lines(self._buf, last_line, last_line + 1, false)[1] or ""
        local lines = (cur == "" or not need_gap or tight) and { line } or { "", line }
        local start = self:_append_lines(lines)
        local row = lines[1] == "" and start + 1 or start
        if self:_grouped() then
            self:_open_agent_segment(row)
            if not self._agent_text_start_row then
                self._agent_text_start_row = row
            end
        end

        local icon_start = #indent
        local detail_start = icon_start + #icon + 1 + #display_name
        local icon_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, row, icon_start, {
            end_col = icon_start + #icon,
            hl_group = "PiToolHeader",
        })
        -- Tool name
        local name_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, row, icon_start + #icon, {
            end_col = detail_start,
            hl_group = "PiToolHeader",
        })
        -- Detail (path etc.) in subdued color
        local detail_extmark
        if detail then
            detail_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, row, detail_start + 2, {
                end_col = #line,
                hl_group = "PiToolCall",
            })
        end

        if tool_call_id then
            self._tool_blocks[tool_call_id] = {
                tool_name = tool_name,
                seq = seq,
                icon_extmark = icon_extmark,
                name_extmark = name_extmark,
                detail_extmark = detail_extmark,
                -- The row's name is fixed; only the detail span after it can
                -- be revised once the result lands (inline_result_text).
                inline_detail = detail,
                inline_detail_start = detail_start,
                tool_input = tool_input,
                inline = true,
            }
        end

        self:_update_status_extmark()
        self:_sync_spinner_timer()
        if not defer_tools_sync then
            self:_sync_status_tools()
        end
        self:_maybe_scroll()
        return
    end

    -- Standard multi-line tool block. A never-collapsing renderer has no
    -- fold to draw, so its header uses a plain indent of the same width
    -- (and no fold highlight) and keeps that prefix in the block record.
    local fold = renderer.always_expanded == true and Tools.GLYPHS.INDENT or Tools.GLYPHS.FOLD_OPEN
    -- Tool summary after the name (inline_text): only dispatch defines one
    -- among block renderers today, so other headers stay byte-identical.
    local detail = renderer.inline_text and renderer.inline_text(self, tool_input) or nil
    detail = detail and Tools.flatten_line(detail) or nil
    local header = fold .. icon .. " " .. display_name .. (detail and ("  " .. detail) or "")
    local name_end = #fold + #icon + 1 + #display_name

    local last_line = self:_content_end_row()
    local cur = vim.api.nvim_buf_get_lines(self._buf, last_line, last_line + 1, false)[1] or ""
    -- Ensure exactly one blank line before block tool header
    local lines = (cur == "" or tight) and { header } or { "", header }
    local start = self:_append_lines(lines)
    local header_row = lines[1] == "" and start + 1 or start
    Tools.set_line_bg(self, header_row)
    if self:_grouped() then
        self:_open_agent_segment(header_row)
        if not self._agent_text_start_row then
            self._agent_text_start_row = header_row
        end
    end

    local icon_start = #fold
    -- Fold indicator highlight (a plain indent needs none)
    if fold == Tools.GLYPHS.FOLD_OPEN then
        vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, 0, {
            end_col = icon_start,
            hl_group = "PiToolBorder",
        })
    end
    local icon_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, icon_start, {
        end_col = icon_start + #icon,
        hl_group = "PiToolHeader",
    })
    vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, icon_start + #icon, {
        end_col = name_end,
        hl_group = "PiToolHeader",
    })
    if detail then
        vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, name_end + 2, {
            end_col = #header,
            hl_group = "PiToolCall",
        })
    end
    -- Spinner virtual text on header (removed on tool end)
    local spinner_virt = vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, #header, {
        virt_text = { { "  " .. self._spinner_frames[self._spinner_index], "PiToolRunning" } },
        virt_text_pos = "inline",
    })

    if renderer.on_start then
        renderer.on_start(self, tool_input)
    end

    if tool_call_id then
        -- tail_extmark marks the last row of the block after on_start.
        -- on_tool_end uses it to insert output at the right position
        -- when multiple tools run in parallel.
        local tail_row = self:_content_end_row()
        self._tool_blocks[tool_call_id] = {
            tool_name = tool_name,
            seq = seq,
            icon_extmark = icon_extmark,
            spinner_extmark = spinner_virt,
            tail_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, tail_row, 0, {}),
            tool_input = tool_input,
            expanded = true,
            header_prefix = fold,
        }
    end
    self:_sync_spinner_timer()
    if not defer_tools_sync then
        self:_sync_status_tools()
    end
    -- Live updates that arrived before the block existed land now.
    self:_flush_tool_updates()
end

--- Format a tool execution duration for the status line. pi reports integer
--- milliseconds from a monotonic clock: sub-second runs read `Took 234ms`,
--- longer ones `Took 1.2s`.
---@param ms number
---@return string
local function format_duration_ms(ms)
    if ms >= 1000 then
        return string.format("Took %.1fs", ms / 1000)
    end
    return string.format("Took %dms", ms)
end

---@param tool_name string
---@param tool_call_id string
---@param result? table
---@param is_error? boolean
---@param opts? { replay?: boolean, started_at?: number, ended_at?: number }
function History:on_tool_end(tool_name, tool_call_id, result, is_error, opts)
    local replay = opts ~= nil and opts.replay == true
    local ended_at = opts and opts.ended_at
    local started_at = opts and opts.started_at
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        self:_pop_text_batch() -- land pending text before closing the block
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        self:_flush_tool_updates() -- latest live update lands before teardown

        local block = tool_call_id and self._tool_blocks[tool_call_id]

        local deferred_member ---@type pi.HistoryRunMember?
        local deferred_run ---@type pi.HistoryRun?
        if not block and type(tool_call_id) == "string" and self:_grouped() then
            -- Hidden (collapsed) grouped run: the block record is deferred (or a
            -- record-only stub) and the member may belong to a sealed run whose
            -- end arrives late. Find the unfinished member by tool call id.
            local open_run = self._run
            local candidates = {}
            if open_run then
                candidates[#candidates + 1] = open_run
            end
            for i = #self._runs, 1, -1 do
                local r = self._runs[i]
                if r ~= open_run then
                    candidates[#candidates + 1] = r
                end
            end
            for _, r in ipairs(candidates) do
                for _, m in ipairs(r.members) do
                    if m.type == "tool" and m.id == tool_call_id and not m.finished then
                        deferred_member = m
                        deferred_run = r
                        break
                    end
                end
                if deferred_member then
                    break
                end
            end
        end

        -- Guard: skip if this tool already finished (race between
        -- tool_execution_end and mark_pending_tools_errored, both scheduled).
        if block and block.finished then
            return
        end
        if deferred_member and deferred_member.finished then
            return
        end
        -- Q3: an end for a call whose start we never saw. Appending its output at
        -- the buffer end would hang it under whatever block happens to be last —
        -- the "output under someone else's header" bug. Synthesize the minimal
        -- block first (same header/icon shape as on_tool_start) and render into
        -- it, leaving every pre-existing row byte-identical.
        local synthesize = not block and not deferred_member and type(tool_call_id) == "string"
        local synthesized_run ---@type pi.HistoryRun?
        local synthesized_member ---@type pi.HistoryRunMember?
        if synthesize and self:_grouped() then
            if is_run_breaker(tool_name) then
                -- Breakers render standalone, sealing whatever run was open.
                self:_run_seal()
            else
                -- In grouped mode a synthesized tool joins the current open run
                -- (opening a new one after trailing content/sealed runs) so its
                -- block stays inside the run geometry and summary accounting.
                if replay then
                    synthesized_run = self:_run_open({ replay = true })
                else
                    synthesized_run = self:_run_open()
                end
                synthesized_member = { type = "tool", name = tool_name, input = nil }
                synthesized_member.id = tool_call_id
                synthesized_member.run = synthesized_run
                synthesized_member.seq = self:_next_tool_seq()
                if replay then
                    synthesized_member.started_at = started_at
                end
                local run = synthesized_run
                run.members[#run.members + 1] = synthesized_member
                run.steps = run.steps + 1
                run.tool_names[#run.tool_names + 1] = tool_name
                if replay then
                    if run.replay then
                        self:_run_note_replay_timing(run, started_at, nil)
                    end
                elseif not run.replay then
                    run.t0 = run.t0 or (vim.uv.hrtime() / 1e9)
                end
            end
        end
        -- Grouped render: fold the result into the run's member record BEFORE
        -- the collapse swap - the pinned rows are built from it.
        local run = block and block.run or synthesized_run or deferred_run
        local member = block and block.run_member or synthesized_member or deferred_member
        if run then
            if member then
                member.is_error = is_error == true
                member.result = result
                member.finished = true
                member.ended_at = ended_at
                if type(result) == "table" and type(result.durationMs) == "number" then
                    member.duration_ms = result.durationMs
                end
            end
            local failed = 0
            for _, m in ipairs(run.members) do
                if m.type == "tool" and m.is_error then
                    failed = failed + 1
                end
            end
            run.failed = failed
            if replay or run.replay then
                -- A live end landing on a replay run (e.g. a rebuild whose run
                -- could not be revived): fold the member's reported duration
                -- and start timestamp into the run's span instead of leaving 0.
                local end_bound = ended_at
                if not replay and type(end_bound) ~= "number" and member and type(member.duration_ms) == "number" then
                    if type(member.started_at) == "number" then
                        end_bound = member.started_at + member.duration_ms
                    end
                end
                if member and type(member.started_at) == "number" then
                    self:_run_note_replay_timing(run, member.started_at, end_bound)
                elseif type(end_bound) == "number" then
                    self:_run_note_replay_timing(run, nil, end_bound)
                end
                if
                    not replay
                    and run.replay
                    and member
                    and type(member.duration_ms) == "number"
                    and (run.elapsed_ms or 0) == 0
                then
                    run.elapsed_ms = member.duration_ms
                    self:_run_render_summary(run)
                end
            elseif not run.aborted then
                run.elapsed_ms = math.max(0, (vim.uv.hrtime() / 1e9 - (run.t0 or (vim.uv.hrtime() / 1e9))) * 1000)
            end
            -- This call stops being live activity (its row leaves the activity
            -- row; the summary keeps counting it).
            if run.active_tools and type(tool_call_id) == "string" then
                run.active_tools[tool_call_id] = nil
            end
        end
        local function render()
            if not block and type(tool_call_id) == "string" then
                block = self._tool_blocks[tool_call_id]
            end
            if block and member then
                block.run = block.run or run
                block.run_member = block.run_member or member
            end
            if synthesize then
                self:_render_tool_start(
                    tool_name,
                    tool_call_id,
                    nil,
                    synthesized_member and synthesized_member.seq or self:_next_tool_seq(),
                    true
                )
                block = self._tool_blocks[tool_call_id]
                if block and synthesized_run then
                    block.run = synthesized_run
                    block.run_member = synthesized_member
                end
            end
            -- pi 1.1.0+ reports the tool's monotonic execution time (ms) on the
            -- `tool_execution_end` event and on replayed ToolResultMessages.
            -- Absent on pi < 1.1.0 and in legacy session records: nil-safe, no
            -- duration text is rendered then.
            local duration_ms
            if type(result) == "table" and type(result.durationMs) == "number" then
                duration_ms = result.durationMs
            end
            if block then
                block.duration_ms = duration_ms
                block.finished = true
                self:_delete_tool_live_update(block)
                -- Remove spinner virtual text from header
                if block.spinner_extmark then
                    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.spinner_extmark)
                    block.spinner_extmark = nil
                end
                -- The last block finishing releases the animation timer when no
                -- status text is holding it.
                self:_sync_spinner_timer()
                self:_sync_status_tools()
            end

            -- Inline tools: append status indicator to the existing line
            if block and block.inline then
                local labels = Config.options.labels
                local status = Tools.resolve_status(result, is_error)
                local is_success = status == "completed"
                -- Keep completed inline tools highlighted; errors stay loud
                local icon_hl = is_success and "PiToolHeader" or "PiToolError"
                local status_icon = sanitize_line(is_success and labels.tool_success or labels.tool_failure)
                local status_hl = is_success and "PiToolStatus" or "PiToolError"

                -- Update icon + name color
                local icon = Tools.get_tool_icon(tool_name)
                local indent = Tools.GLYPHS.INDENT
                local display_name = Tools.flatten_line(Tools.tool_display_name(tool_name, block.tool_input))
                local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.icon_extmark, {})
                if not pos[1] then
                    return
                end
                vim.api.nvim_buf_set_extmark(self._buf, ns, pos[1], #indent, {
                    id = block.icon_extmark,
                    end_col = #indent + #icon,
                    hl_group = icon_hl,
                })
                -- Fade tool name too
                if block.name_extmark then
                    local name_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.name_extmark, {})
                    if name_pos[1] then
                        local name_end = #indent + #icon + 1 + #display_name
                        vim.api.nvim_buf_set_extmark(self._buf, ns, name_pos[1], #indent + #icon, {
                            id = block.name_extmark,
                            end_col = name_end,
                            hl_group = icon_hl,
                        })
                    end
                end

                -- A renderer may revise the inline detail once the result is known.
                -- A dispatch row is written before its batch result exists, so it
                -- can only name the checkout the item *asked* for then; the result
                -- item carries the one it actually got. Only a renderer that
                -- declares `inline_result_text` is touched — a nil return from any
                -- other tool must never read as "drop the detail". Rewrite just the
                -- detail span after the tool name, leaving the icon/name extmarks
                -- alone.
                local renderer = Tools.get_renderer(tool_name)
                if renderer.inline_result_text then
                    local new_detail = renderer.inline_result_text(block.tool_input, result, is_error)
                    new_detail = new_detail and Tools.flatten_line(new_detail) or nil
                    if new_detail ~= block.inline_detail then
                        local row = pos[1]
                        local cur = vim.api.nvim_buf_get_lines(self._buf, row, row + 1, false)[1] or ""
                        local from = math.min(block.inline_detail_start or #cur, #cur)
                        local replacement = new_detail and { "  " .. new_detail } or {}
                        self:_with_modifiable(function()
                            vim.api.nvim_buf_set_text(self._buf, row, from, row, #cur, replacement)
                        end)
                        if new_detail then
                            local line_now = vim.api.nvim_buf_get_lines(self._buf, row, row + 1, false)[1] or ""
                            block.detail_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, row, from + 2, {
                                id = block.detail_extmark,
                                end_col = #line_now,
                                hl_group = "PiToolCall",
                            })
                        elseif block.detail_extmark then
                            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.detail_extmark)
                            block.detail_extmark = nil
                        end
                        block.inline_detail = new_detail
                    end
                end

                -- Append status as virtual text at end of line (silent on success)
                local extra = renderer.inline_status and renderer.inline_status(result, is_error) or nil
                local row = pos[1]
                local line = vim.api.nvim_buf_get_lines(self._buf, row, row + 1, false)[1] or ""
                local virt = {}
                if extra then
                    virt[#virt + 1] = { " " .. extra, "PiToolStatus" }
                end
                if duration_ms then
                    virt[#virt + 1] = { "  " .. format_duration_ms(duration_ms), "PiToolStatus" }
                end
                if not is_success then
                    virt[#virt + 1] = { "  " .. status_icon, status_hl }
                end
                if #virt > 0 then
                    vim.api.nvim_buf_set_extmark(self._buf, ns, row, #line, {
                        virt_text = virt,
                        virt_text_pos = "inline",
                    })
                end

                self._needs_breathing_line = true
                self:_update_status_extmark()
                if self:_should_auto_scroll() then
                    self:_scroll_to_bottom()
                end
                return
            end

            -- Compute insertion point: after the tool block's on_start content.
            -- When tools run in parallel, multiple headers are appended before
            -- any on_tool_end fires, so we must insert output at the correct
            -- position rather than appending at the buffer end.
            local insert_at ---@type integer?
            if block and block.tail_extmark then
                local tail_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.tail_extmark, {})
                if tail_pos[1] then
                    insert_at = tail_pos[1] + 1
                end
            end

            local output_start = insert_at or (self:_content_end_row() + 1)

            local renderer = Tools.get_renderer(tool_name)
            if renderer.on_end then
                insert_at = renderer.on_end(self, block and block.tool_input, result, is_error, insert_at)
            end

            -- Mark the first output line (if renderer.on_end added anything)
            local output_end = insert_at or (self:_content_end_row() + 1)
            if block and output_end > output_start then
                block.output_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, output_start, 0, {})
            end

            local labels = Config.options.labels
            local status = Tools.resolve_status(result, is_error)
            local is_success = status == "completed"
            local grouped_member_footer = not is_success
                and (self._grouped_member_replay == true or (self:_grouped() and run ~= nil))
            -- Silent success: blank line as structural end marker + breathing room.
            -- Error: indented error text, no border. A grouped member block puts
            -- the actionable reason on its footer (glyph PiToolError, reason
            -- PiToolCall) unless the body already shows that reason, in which
            -- case the footer degrades to the classic whole-row status line;
            -- classic and breaker blocks keep the status footer.
            local footer = ""
            local footer_hl = is_success and "PiToolStatus" or "PiToolError" ---@type string?
            local footer_glyph = nil ---@type string?
            local footer_prefix = nil ---@type string?
            if not is_success then
                local glyph = sanitize_line(labels.tool_failure)
                if grouped_member_footer then
                    local prefix = Tools.GLYPHS.INDENT .. glyph .. " "
                    local raw_reason = Tools.tool_error_line(tool_name, result, is_error)
                    local reason = ""
                    if raw_reason ~= nil then
                        reason = Tools.strip_failure_mark(raw_reason, labels.tool_failure)
                    end
                    if reason == "" then
                        reason = status
                    end
                    reason = sanitize_line(reason)
                    -- Only a reason the body actually shows may be dropped from
                    -- the footer. `output_start`/`output_end` are the 0-based
                    -- rows `on_end` just wrote (the footer itself is not in
                    -- them yet); flatten the way the body was flattened and
                    -- look for the stripped reason. An empty reason (status
                    -- fallback already applied above only when it was blank,
                    -- so this stays a positive check) never degrades.
                    local reason_in_body = false
                    if reason ~= "" and output_end > output_start then
                        local body_lines = vim.api.nvim_buf_get_lines(self._buf, output_start, output_end, false)
                        local body_text = Tools.flatten_line(table.concat(body_lines, "\n"))
                        local needle = Tools.flatten_line(reason)
                        reason_in_body = needle ~= "" and body_text:find(needle, 1, true) ~= nil
                    end
                    if reason_in_body then
                        footer = Tools.GLYPHS.INDENT .. glyph .. " " .. status
                        footer_hl = "PiToolError"
                    else
                        local budget = math.max(PINNED_MIN_BUDGET, self:_history_width() - 1)
                        local available = budget - vim.fn.strdisplaywidth(prefix)
                        if available >= 1 then
                            footer = prefix .. Tools.truncate_line(reason, available)
                            if vim.fn.strdisplaywidth(footer) > budget then
                                footer = Tools.truncate_line(footer, budget)
                            end
                        else
                            footer = Tools.truncate_line(prefix .. reason, budget)
                        end
                        footer_glyph = glyph
                        footer_prefix = prefix
                        footer_hl = nil
                    end
                else
                    footer = Tools.GLYPHS.INDENT .. glyph .. " " .. status
                end
            end
            local start
            if insert_at then
                start, insert_at = self:_insert_lines(insert_at, { footer })
            else
                start = self:_append_lines({ footer })
            end
            local footer_extmark
            if footer_hl ~= nil then
                footer_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, start, 0, {
                    end_col = #footer,
                    hl_group = footer_hl,
                    line_hl_group = "PiToolBody",
                })
            else
                footer_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, start, 0, {
                    end_col = #footer,
                    line_hl_group = "PiToolBody",
                })
            end
            if grouped_member_footer and footer_glyph ~= nil and #footer_glyph > 0 then
                local glyph_start = #Tools.GLYPHS.INDENT
                local glyph_end = glyph_start + #footer_glyph
                if #footer >= glyph_end and footer:sub(glyph_start + 1, glyph_end) == footer_glyph then
                    vim.api.nvim_buf_set_extmark(self._buf, ns, start, glyph_start, {
                        end_col = glyph_end,
                        hl_group = "PiToolError",
                    })
                end
            end
            if grouped_member_footer and footer_prefix ~= nil then
                local reason_start = math.min(#footer_prefix, #footer)
                if #footer > reason_start then
                    vim.api.nvim_buf_set_extmark(self._buf, ns, start, reason_start, {
                        end_col = #footer,
                        hl_group = "PiToolCall",
                    })
                end
            end

            if block then
                local icon_hl = is_success and "PiToolHeader" or "PiToolError"
                local icon = Tools.get_tool_icon(tool_name)
                local fold = block.header_prefix or Tools.GLYPHS.FOLD_OPEN
                local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.icon_extmark, {})
                if pos[1] then
                    vim.api.nvim_buf_set_extmark(self._buf, ns, pos[1], #fold, {
                        id = block.icon_extmark,
                        end_col = #fold + #icon,
                        hl_group = icon_hl,
                    })
                    -- Batch/summary status as header virtual text. Block path only:
                    -- inline tools render the same field in their branch above.
                    local extra = renderer.inline_status and renderer.inline_status(result, is_error) or nil
                    local virt = {}
                    if extra then
                        virt[#virt + 1] = { " " .. extra, "PiToolStatus" }
                    end
                    if duration_ms then
                        virt[#virt + 1] = { "  " .. format_duration_ms(duration_ms), "PiToolStatus" }
                    end
                    if #virt > 0 then
                        local header_line = vim.api.nvim_buf_get_lines(self._buf, pos[1], pos[1] + 1, false)[1] or ""
                        vim.api.nvim_buf_set_extmark(self._buf, ns, pos[1], #header_line, {
                            virt_text = virt,
                            virt_text_pos = "inline",
                        })
                    end
                end
                block.end_extmark = footer_extmark
                block.end_hl_group = footer_hl
                block.expanded = true
                self:_maybe_collapse_tool(tool_call_id)
            end

            self._needs_breathing_line = true

            if self:_should_auto_scroll() then
                self:_scroll_to_bottom()
            end
        end
        if run and self:_run_defers_render(run) then
            self._needs_breathing_line = true
            if block then
                block.finished = true
                if type(result) == "table" and type(result.durationMs) == "number" then
                    block.duration_ms = result.durationMs
                end
            elseif type(tool_call_id) == "string" then
                -- Record-only stub so state queries (`block.run`, `finished`,
                -- statusline counts) see this deferred/synthesized end.
                ---@diagnostic disable-next-line: missing-fields
                local stub = {
                    tool_name = tool_name,
                    seq = member and member.seq or nil,
                    tool_input = member and member.input or nil,
                    inline = Tools.is_inline(Tools.get_renderer(tool_name), member and member.input or nil),
                    finished = true,
                    expanded = true,
                    run = run,
                    run_member = member,
                }
                if type(result) == "table" and type(result.durationMs) == "number" then
                    stub.duration_ms = result.durationMs
                end
                self._tool_blocks[tool_call_id] = stub
            end
            if member and (member.is_error or member.name == "edit" or member.name == "write") then
                self:_run_refresh_pinned(run)
            end
        end
        if run then
            self:_with_run(run, render)
        else
            render()
        end
    end)
end

--- Collapse a tool block based on per-renderer visible line thresholds.
---@param tool_call_id string
function History:_maybe_collapse_tool(tool_call_id)
    local block = self._tool_blocks[tool_call_id]
    if not block or not block.end_extmark then
        return
    end

    local header_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.icon_extmark, {})
    local footer_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.end_extmark, {})
    local header_row = header_pos[1]
    local footer_row = footer_pos[1]
    if not header_row or not footer_row then
        return
    end
    local inner_start = header_row + 1

    local renderer = Tools.get_renderer(block.tool_name)
    -- Return before the width computation below: width elision lives inside
    -- Tools.should_collapse, and leaving collapsed_inner_lines nil is what makes
    -- <Tab> / pi.toggle_history_blocks() inert for a never-folding block.
    if renderer.always_expanded then
        return
    end
    local input_vis = renderer.input_visible or math.huge
    local output_vis = renderer.output_visible or math.huge

    local input_lines, output_lines, has_output = Tools.extract_tool_sections(self, block)
    -- Subtract indent width so truncation accounts for body line prefix
    local win_width = self._win and vim.api.nvim_win_is_valid(self._win) and vim.api.nvim_win_get_width(self._win) or 0
    local indent_w = vim.fn.strdisplaywidth(Tools.GLYPHS.INDENT)
    local gutters = (self._win and vim.wo[self._win].foldcolumn or "0")
    local gutter_w = tonumber(gutters) or 0
    local max_width = win_width > 0 and (win_width - indent_w - gutter_w) or 0
    if not Tools.should_collapse(input_lines, output_lines, input_vis, output_vis, max_width) then
        return
    end
    local collapsed, specs =
        Tools.build_collapsed_view(input_lines, output_lines, has_output, input_vis, output_vis, max_width)

    -- Save expanded state
    block.expanded_inner_lines = vim.api.nvim_buf_get_lines(self._buf, inner_start, footer_row, false)
    block.expanded_inner_extmarks = capture_extmarks(self._buf, ns, inner_start, footer_row - 1)
    block.collapsed_inner_lines = collapsed
    block.collapsed_specs = specs

    if self._blocks_expanded then
        block.expanded = true
        return
    end

    -- Replace inner content
    vim.api.nvim_buf_clear_namespace(self._buf, ns, inner_start, footer_row)
    -- The clear above falls inside the output section, so it deletes the
    -- output extmark: drop the now-stale id or later lookups would resolve
    -- nothing (extract_tool_sections) or resurrect a dead anchor.
    block.output_extmark = nil
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, inner_start, footer_row, false, collapsed)
    end)
    Tools.apply_collapsed_extmarks(self, inner_start, specs, collapsed)
    apply_mapped_ansi(
        self,
        inner_start,
        Tools.map_collapsed_ansi(
            collapsed,
            specs,
            block.expanded_inner_lines,
            ansi_marks_of(block.expanded_inner_extmarks)
        )
    )
    reanchor_end_extmark(self, block, inner_start + #collapsed)

    block.expanded = false
    -- Update fold indicator on header (always_expanded blocks never reach
    -- here: `_maybe_collapse_tool` returned early, so the prefix is a fold).
    self:_with_modifiable(function()
        local line = vim.api.nvim_buf_get_lines(self._buf, header_row, header_row + 1, false)[1] or ""
        local prefix = block.header_prefix or Tools.GLYPHS.FOLD_OPEN
        if line:sub(1, #prefix) == prefix then
            vim.api.nvim_buf_set_text(self._buf, header_row, 0, header_row, #prefix, { Tools.GLYPHS.FOLD_CLOSE })
        end
    end)
    self:_refresh_tool_run_snapshot(block)
end

---@param target_block pi.ToolBlock
---@param expanded boolean
---@param skip_run_refresh? boolean caller batches run snapshot refreshes itself
---@return boolean changed true if a tool block was changed
function History:_set_tool_block_expanded(target_block, expanded, skip_run_refresh)
    if not target_block.end_extmark or not target_block.collapsed_inner_lines then
        return false
    end
    if target_block.expanded == expanded then
        return false
    end

    local header_row = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, target_block.icon_extmark, {})[1]
    local footer_row = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, target_block.end_extmark, {})[1]
    if not header_row or not footer_row then
        return false
    end
    local inner_start = header_row + 1

    vim.api.nvim_buf_clear_namespace(self._buf, ns, inner_start, footer_row)
    self:_with_modifiable(function()
        if expanded then
            vim.api.nvim_buf_set_lines(self._buf, inner_start, footer_row, false, target_block.expanded_inner_lines)
            restore_extmarks(self._buf, ns, inner_start, target_block.expanded_inner_extmarks)
        else
            vim.api.nvim_buf_set_lines(self._buf, inner_start, footer_row, false, target_block.collapsed_inner_lines)
            Tools.apply_collapsed_extmarks(
                self,
                inner_start,
                target_block.collapsed_specs,
                target_block.collapsed_inner_lines
            )
        end
    end)
    local written = expanded and target_block.expanded_inner_lines or target_block.collapsed_inner_lines
    if not expanded then
        apply_mapped_ansi(
            self,
            inner_start,
            Tools.map_collapsed_ansi(
                target_block.collapsed_inner_lines,
                target_block.collapsed_specs,
                target_block.expanded_inner_lines or {},
                ansi_marks_of(target_block.expanded_inner_extmarks or {})
            )
        )
    end
    reanchor_end_extmark(self, target_block, inner_start + #written)
    target_block.expanded = expanded
    -- Toggle fold indicator on header line (an always_expanded header carries
    -- a plain indent, never a fold glyph, so it is left untouched).
    self:_with_modifiable(function()
        local line = vim.api.nvim_buf_get_lines(self._buf, header_row, header_row + 1, false)[1] or ""
        local prefix = target_block.header_prefix or Tools.GLYPHS.FOLD_OPEN
        if prefix ~= Tools.GLYPHS.INDENT then
            local new_fold = expanded and Tools.GLYPHS.FOLD_OPEN or Tools.GLYPHS.FOLD_CLOSE
            local old_fold = expanded and Tools.GLYPHS.FOLD_CLOSE or Tools.GLYPHS.FOLD_OPEN
            if line:sub(1, #old_fold) == old_fold then
                vim.api.nvim_buf_set_text(self._buf, header_row, 0, header_row, #old_fold, { new_fold })
            end
        end
    end)
    if not skip_run_refresh then
        self:_refresh_tool_run_snapshot(target_block)
    end
    return true
end

--- Toggle expand/collapse for the tool block under the cursor.
---@return boolean toggled true if a tool block was toggled
function History:toggle_tool_block()
    local win = self:win()
    if not win then
        return false
    end
    local cursor_row = vim.api.nvim_win_get_cursor(win)[1] - 1 -- 0-indexed

    -- Find the block containing the cursor
    for _, block in pairs(self._tool_blocks) do
        if block.end_extmark and block.collapsed_inner_lines then
            local h = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.icon_extmark, {})[1]
            local f = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.end_extmark, {})[1]
            if h and f and cursor_row >= h and cursor_row <= f then
                return self:_set_tool_block_expanded(block, not block.expanded)
            end
        end
    end

    return false
end

---@return boolean expanded true when all currently toggleable blocks are expanded
function History:_all_blocks_expanded()
    local saw_block = false

    for _, run in ipairs(self._runs) do
        saw_block = true
        if not run.expanded then
            return false
        end
    end

    if self._startup_block_compact_lines and self._startup_block_expanded_lines then
        saw_block = true
        if not self._startup_block_expanded then
            return false
        end
    end

    for _, block in ipairs(self._compaction_blocks) do
        saw_block = true
        if not block.expanded then
            return false
        end
    end

    for _, block in pairs(self._tool_blocks) do
        if block.end_extmark and block.collapsed_inner_lines then
            saw_block = true
            if not block.expanded then
                return false
            end
        end
    end

    for _, block in ipairs(self._thinking_blocks) do
        if block.visible then
            saw_block = true
            if not block.expanded then
                return false
            end
        end
    end

    return saw_block and true or self._blocks_expanded
end

--- Set the global expanded state for history blocks.
---@param expanded boolean
---@return boolean changed true if any block state changed
function History:set_blocks_expanded(expanded)
    self._blocks_expanded = expanded
    local changed = false
    -- Runs first when expanding: their member blocks only exist once the run
    -- is shown. Collapsing goes the other way round (blocks, then runs).
    if expanded then
        for _, run in ipairs(self._runs) do
            changed = self:_run_set_expanded(run, true) or changed
        end
    end
    changed = self:_set_startup_block_expanded(expanded) or changed

    for _, block in ipairs(self._compaction_blocks) do
        changed = self:_set_compaction_block_expanded(block, expanded) or changed
    end

    -- Batch the run snapshot refresh: capturing once per toggled block re-read
    -- the whole run per member (O(members²)); collect the distinct runs and
    -- refresh each once after every member toggle has landed.
    local touched_runs, touched = {}, {}
    for _, block in pairs(self._tool_blocks) do
        local toggled = self:_set_tool_block_expanded(block, expanded, true)
        changed = toggled or changed
        if toggled and block.run and not touched_runs[block.run] then
            touched_runs[block.run] = true
            touched[#touched + 1] = block.run
        end
    end

    for _, block in ipairs(self._thinking_blocks) do
        if block.visible and block.expanded ~= expanded then
            -- Use the same toggle logic as toggle_thinking_block
            local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.anchor, {})
            local anchor_row = pos[1]
            if anchor_row then
                if expanded then
                    -- Expand
                    if block.virt_id then
                        pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.virt_id)
                        block.virt_id = nil
                    end
                    local header_offset = block.leading_blank == false and 0 or 1
                    local block_lines = self:_build_thinking_block(block.header, block.lines, block.leading_blank)
                    self:_with_modifiable(function()
                        vim.api.nvim_buf_set_lines(
                            self._buf,
                            anchor_row,
                            anchor_row + block.line_count,
                            false,
                            block_lines
                        )
                    end)
                    self:_apply_thinking_hl(anchor_row + header_offset, #block_lines - 1 - header_offset)
                    block.line_count = #block_lines
                    block.expanded = true
                    changed = true
                else
                    -- Collapse
                    local label = sanitize_line(Config.options.labels.thinking)
                    local header_text = label .. " " .. block.header
                    local header_offset = block.leading_blank == false and 0 or 1
                    local collapsed = block.leading_blank == false and { header_text } or { "", header_text }
                    self:_with_modifiable(function()
                        vim.api.nvim_buf_set_lines(
                            self._buf,
                            anchor_row,
                            anchor_row + block.line_count,
                            false,
                            collapsed
                        )
                    end)
                    self:_apply_thinking_hl(anchor_row + header_offset, 1)
                    local flat = sanitize_line(Text.thinking_flat(block.lines))
                    local pw = self:_thinking_preview_width(header_text)
                    block.virt_id = self:_set_thinking_preview(
                        anchor_row + header_offset,
                        Text.thinking_head(flat, pw),
                        block.virt_id
                    )
                    block.line_count = block.leading_blank == false and 1 or 2
                    block.expanded = false
                    changed = true
                end
            end
        end
    end

    -- After both member loops, so a run's single capture sees tool AND
    -- thinking toggles. A collapsed run no-ops inside `_run_refresh_expanded`.
    for _, run in ipairs(touched) do
        self:_run_refresh_expanded(run)
    end

    if not expanded then
        for _, run in ipairs(self._runs) do
            changed = self:_run_set_expanded(run, false) or changed
        end
    end

    return changed
end

--- Toggle the global expanded state for history blocks.
---@return boolean changed true if any block state changed
function History:toggle_blocks_expanded()
    return self:set_blocks_expanded(not self:_all_blocks_expanded())
end

--- Raw (still escape-bearing) live-update text. Sanitizing happens on the way
--- into the buffer so `Ansi.scan` can turn SGR sequences into highlight spans.
---@param msg table?
---@return string?
local function extract_tool_update_text(msg)
    local partial = msg and msg.partialResult
    local content = partial and partial.content
    if type(content) == "string" then
        local trimmed = vim.trim(content)
        return trimmed ~= "" and trimmed or nil
    end
    if type(content) ~= "table" then
        return nil
    end
    local parts = {}
    for _, item in ipairs(content) do
        if type(item) == "table" and item.type == "text" and type(item.text) == "string" then
            parts[#parts + 1] = item.text
        elseif type(item) == "string" then
            parts[#parts + 1] = item
        end
    end
    if #parts == 0 then
        return nil
    end
    local trimmed = vim.trim(table.concat(parts, "\n"))
    return trimmed ~= "" and trimmed or nil
end

---@param text string
---@return string[]
local function build_tool_live_update_lines(text)
    local output_lines = vim.split(text, "\n", { plain = true })
    local fences = 0
    for _, line in ipairs(output_lines) do
        if line:match("^```") then
            fences = fences + 1
        end
    end
    if fences % 2 == 1 then
        output_lines[#output_lines + 1] = "```"
    end

    local lines = { "" }
    vim.list_extend(lines, output_lines)
    return lines
end

---@param start_row integer
---@param lines string[]
---@param items? pi.AnsiItem[] escape-free texts + SGR spans for `lines`
function History:_apply_tool_live_update_extmarks(start_row, lines, items)
    Tools.set_border(self, start_row, Tools.GLYPHS.INDENT)
    for i = 2, #lines do
        local row = start_row + i - 1
        Tools.set_border(self, row, Tools.GLYPHS.INDENT)
        local line = lines[i] or ""
        if #line > 0 then
            vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
                end_col = #line,
                hl_group = "PiToolOutput",
                priority = 200,
            })
        end
    end
    if items then
        Ansi.apply(self._buf, ns, start_row, items)
    end
end

--- Exclusive end row of a block's live update region.
---
--- The region is described by two extmarks (a start mark and a zero-width
--- left-gravity end boundary), never by a remembered row count: with
--- concurrent tool calls the neighbours keep inserting rows above and below,
--- and a blind `start + live_update_line_count` range ate the next block's
--- rows (DESIGN.md §5.1 I3 / §5.3). A missing or invalid end mark yields no
--- range at all — a deletion must never reach outside the pair.
---@param block pi.ToolBlock
---@param start_row integer? 0-indexed first row of the region
---@return integer? end_row exclusive end row; nil when there is no usable range
function History:_tool_live_update_end_row(block, start_row)
    if not start_row or not block.live_update_end_extmark then
        return nil
    end
    local end_row = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.live_update_end_extmark, {})[1]
    if not end_row or end_row < start_row then
        return nil
    end
    end_row = math.min(end_row, vim.api.nvim_buf_line_count(self._buf))
    if end_row <= start_row then
        return nil
    end
    return end_row
end

---@param block pi.ToolBlock
function History:_delete_tool_live_update(block)
    if not block.live_update_extmark then
        block.live_update_end_extmark = nil
        block.live_update_line_count = nil
        return
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.live_update_extmark, {})
    local start_row = pos[1]
    local end_row = self:_tool_live_update_end_row(block, start_row)
    local end_id = block.live_update_end_extmark
    block.live_update_extmark = nil
    block.live_update_end_extmark = nil
    block.live_update_line_count = nil
    if end_id then
        pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, end_id)
    end
    if not start_row or not end_row then
        return
    end
    vim.api.nvim_buf_clear_namespace(self._buf, ns, start_row, end_row)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, start_row, end_row, false, {})
    end)
end

---@param tool_name string
---@param tool_call_id string
---@param msg table
function History:on_tool_update(tool_name, tool_call_id, msg)
    if type(tool_call_id) ~= "string" then
        return
    end
    if not self._tool_blocks[tool_call_id] and not self._tool_start_pending[tool_call_id] then
        return
    end
    -- Latest update wins: intermediate partial outputs are superseded.
    self._pending_tool_updates[tool_call_id] = msg
    self:_ensure_stream_timer()
end

--- Apply the latest coalesced live update for a tool block.
---@param tool_call_id string
---@param msg table
function History:_apply_tool_update(tool_call_id, msg)
    local block = self._tool_blocks[tool_call_id]
    if not block or block.finished or block.inline then
        return
    end

    -- A renderer may derive live rows from the message itself (codemode streams
    -- its nested calls in `partialResult.details`, with no text at all).
    local renderer = Tools.get_renderer(block.tool_name)
    local lines = renderer.on_update and renderer.on_update(self, block.tool_input, msg) or nil
    if not lines then
        local text = extract_tool_update_text(msg)
        if not text then
            return
        end
        lines = build_tool_live_update_lines(text)
    end

    -- Lex the raw rows first: SGR becomes extmark spans and the buffer only
    -- ever receives escape-free text (see ui/chat/ansi.lua).
    local items = Ansi.scan(lines)
    for i, item in ipairs(items) do
        lines[i] = item.text
    end

    local start_row
    if block.live_update_extmark and block.live_update_end_extmark then
        local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.live_update_extmark, {})
        start_row = pos[1]
        local end_row = self:_tool_live_update_end_row(block, start_row)
        if start_row and end_row then
            -- Replace exactly this block's live rows: the range comes from the
            -- anchored boundaries, so a neighbour's rows can never be swept in.
            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.live_update_end_extmark)
            vim.api.nvim_buf_clear_namespace(self._buf, ns, start_row, end_row)
            self:_with_modifiable(function()
                vim.api.nvim_buf_set_lines(self._buf, start_row, end_row, false, lines)
            end)
        elseif start_row then
            -- Live region currently holds no rows (e.g. cleared mid-flight):
            -- grow it from its start anchor.
            if block.live_update_end_extmark then
                pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.live_update_end_extmark)
            end
            self:_with_modifiable(function()
                vim.api.nvim_buf_set_lines(self._buf, start_row, start_row, false, lines)
            end)
        else
            block.live_update_extmark = nil
            if block.live_update_end_extmark then
                pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.live_update_end_extmark)
            end
            block.live_update_end_extmark = nil
            block.live_update_line_count = nil
        end
    elseif block.live_update_extmark then
        -- Start mark without a usable end pair: never use a remembered row
        -- count to guess the other boundary. Drop the stale state instead.
        pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.live_update_extmark)
        block.live_update_extmark = nil
        block.live_update_end_extmark = nil
        block.live_update_line_count = nil
    end

    if not start_row then
        if not block.tail_extmark then
            return
        end
        local tail_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.tail_extmark, {})
        if not tail_pos[1] then
            return
        end
        start_row = tail_pos[1] + 1
        self:_with_modifiable(function()
            vim.api.nvim_buf_set_lines(self._buf, start_row, start_row, false, lines)
        end)
    end

    -- Start mark: default gravity (an insert at its row pushes it down, so the
    -- region never swallows rows inserted above it). End boundary: zero-width
    -- with left gravity (an insert exactly at the region end does not extend
    -- the region).
    block.live_update_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, start_row, 0, {})
    block.live_update_end_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, start_row + #lines, 0, {
        right_gravity = false,
    })
    block.live_update_line_count = #lines
    self:_apply_tool_live_update_extmarks(start_row, lines, items)
    self:_refresh_tool_run_snapshot(block)
    self:_update_status_extmark()
    if self:_should_auto_scroll() then
        self:_scroll_to_bottom()
    end
end

--- Mark all pending (unfinished) tool blocks as errored.
--- Called on message_end when the assistant message was aborted or errored,
--- mirroring TUI behaviour that closes out hanging tool blocks.
---@param error_message string
function History:mark_pending_tools_errored(error_message)
    ---@type { id: string, name: string, seq: integer, block?: pi.ToolBlock, member?: pi.HistoryRunMember }[]
    local pending = {}
    local seen = {}
    for id, block in pairs(self._tool_blocks) do
        if not block.finished then
            pending[#pending + 1] = { id = id, name = block.tool_name, seq = block.seq or 0, block = block }
            seen[id] = true
        end
    end
    if self:_grouped() then
        for _, run in ipairs(self._runs) do
            for _, m in ipairs(run.members) do
                if m.type == "tool" and m.id and not m.finished and not seen[m.id] and not self._tool_blocks[m.id] then
                    seen[m.id] = true
                    pending[#pending + 1] = { id = m.id, name = m.name, seq = m.seq or 0, member = m }
                end
            end
        end
    end
    if #pending == 0 then
        return
    end
    -- Close in emission order: `pairs()` order is arbitrary and made abort
    -- rendering (footer order, screenshots, tests) non-reproducible.
    table.sort(pending, function(a, b)
        return a.seq < b.seq
    end)
    -- Grouped render: an abort closes its affected runs deterministically.
    -- Mark each affected run aborted (once) and drop its wall-time duration;
    -- the scheduled on_tool_end callbacks below must not re-apply hrtime.
    if self:_grouped() then
        for _, p in ipairs(pending) do
            local p_run = p.block and p.block.run or (p.member and p.member.run)
            if p_run and not p_run.aborted then
                p_run.aborted = true
                p_run.elapsed_ms = 0
                p_run.active_thinking = nil
                p_run.active_tools = nil
                self:_run_render_summary(p_run)
                self:_sync_spinner_timer()
            end
        end
    end
    local error_result = { content = { { type = "text", text = error_message } } }
    -- The closures only schedule their own on_tool_end callbacks (each of which
    -- wraps its member update in the run), so no run wrapper is needed here.
    for _, p in ipairs(pending) do
        self:on_tool_end(p.name, p.id, error_result, true)
    end
end

-- ---------------------------------------------------------------------------
-- Direct bash execution blocks (! commands, RPC `bash`)
-- ---------------------------------------------------------------------------

--- Display cap for streamed bash output, mirroring the TUI's DEFAULT_MAX_LINES.
--- Once hit, rendering stops (with a note) until the final response replaces
--- the region with the backend-truncated tail.
local BASH_DISPLAY_MAX = 2000

---@class pi.BashBlock
---@field id string
---@field command string
---@field exclude_from_context boolean
---@field header_extmark integer header row anchor
---@field inner_offset integer lines from header to first output row (header + command body)
---@field spinner_extmark integer?
---@field end_extmark integer footer row anchor (trails the last output row)
---@field partial string unflushed incomplete output line
---@field partial_rendered boolean partial is currently rendered as a line
---@field rendered_lines integer completed output lines rendered so far
---@field display_capped boolean display cap hit; rendering paused
---@field finished boolean

--- Insert output lines into a bash block just before its footer marker.
---@param block pi.BashBlock
---@param lines string[]
---@param hl_group? string
function History:_bash_insert_output(block, lines, hl_group)
    local footer_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.end_extmark, {})
    if not footer_pos[1] then
        return
    end
    local row = footer_pos[1]
    -- Lex the raw lines first: SGR becomes extmark spans while the buffer only
    -- receives escape-free text. Flatten newlines so a malformed status string
    -- can never take the whole insert down.
    local raw_lines = {}
    for i, line in ipairs(lines) do
        if type(line) ~= "string" then
            line = line == nil and "" or tostring(line)
        end
        raw_lines[i] = (line:gsub("[\r\n]+", " "))
    end
    local items = Ansi.scan(raw_lines)
    local clean_lines = {}
    for i, item in ipairs(items) do
        clean_lines[i] = item.text
    end
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, row, row, false, clean_lines)
    end)
    hl_group = hl_group or "PiBashOutput"
    for i, line in ipairs(clean_lines) do
        local r = row + i - 1
        Tools.set_border(self, r, Tools.GLYPHS.INDENT)
        if #line > 0 then
            vim.api.nvim_buf_set_extmark(self._buf, ns, r, 0, {
                end_col = #line,
                hl_group = hl_group,
                priority = 200,
            })
        end
    end
    Ansi.apply(self._buf, ns, row, items)
end

--- Delete the rendered partial line (if any) from a bash block.
---@param block pi.BashBlock
function History:_bash_clear_partial(block)
    if not block.partial_rendered then
        return
    end
    block.partial_rendered = false
    local footer_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.end_extmark, {})
    if not footer_pos[1] or footer_pos[1] == 0 then
        return
    end
    local row = footer_pos[1] - 1
    vim.api.nvim_buf_clear_namespace(self._buf, ns, row, row + 1)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, row, row + 1, false, {})
    end)
end

--- Render the header of a direct bash execution block and register the block.
---@param id string
---@param command string
---@param exclude_from_context? boolean
function History:on_bash_start(id, command, exclude_from_context)
    -- Set synchronously so streamed output for this block accumulates before
    -- this scheduled callback creates the block.
    self._bash_start_pending[id] = true
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        -- Land pending text before the block. Queued output survives: it
        -- drains after the block exists (below), while the flag is still set.
        self:_pop_text_batch()
        self:_drop_prose_tail()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            self._bash_start_pending[id] = nil
            return
        end
        -- Grouped render: a direct bash execution is a run breaker.
        if self:_grouped() then
            self:_run_seal()
        end
        self:_begin_conversation_content()
        self._needs_separator = false
        self._needs_breathing_line = false
        local tight = self:_caption_ends_content()

        local fold = Tools.GLYPHS.FOLD_OPEN
        local cmd_lines = vim.split(Tools.sanitize_text(command), "\n", { plain = true })
        local header = fold .. "$ " .. cmd_lines[1]

        local last_line = self:_content_end_row()
        local cur = vim.api.nvim_buf_get_lines(self._buf, last_line, last_line + 1, false)[1] or ""
        -- Ensure exactly one blank line before the block header
        local lines = (cur == "" or tight) and { header } or { "", header }
        local start = self:_append_lines(lines)
        local header_row = lines[1] == "" and start + 1 or start
        Tools.set_line_bg(self, header_row)
        if self:_grouped() then
            self:_open_agent_segment(header_row)
            if not self._agent_text_start_row then
                self._agent_text_start_row = header_row
            end
        end

        vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, 0, {
            end_col = #fold,
            hl_group = "PiToolBorder",
        })
        -- Excluded-from-context commands (!!) render dim, like the TUI's dim
        -- border. PiToolCall is the main body level now (normal text color), so
        -- the dim header borrows the border group instead to stay receded.
        local header_hl = exclude_from_context and "PiToolBorder" or "PiBashHeader"
        vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, #fold, {
            end_col = #header,
            hl_group = header_hl,
        })
        local spinner_virt = vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, #header, {
            virt_text = { { "  " .. self._spinner_frames[self._spinner_index], "PiToolRunning" } },
            virt_text_pos = "inline",
        })

        -- Multi-line commands: remaining lines render as indented input body.
        for i = 2, #cmd_lines do
            local row = self:_append_lines({ cmd_lines[i] })
            Tools.set_border(self, row, Tools.GLYPHS.INDENT)
            if #cmd_lines[i] > 0 then
                vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
                    end_col = #cmd_lines[i],
                    hl_group = "PiToolCall",
                })
            end
        end

        -- Footer placeholder line: output grows above it. The end_extmark
        -- trails the last output row (inserts happen at its row, pushing it
        -- down). The output start is derived from the header anchor plus the
        -- fixed command-body offset, since plain row anchors move with the
        -- footer on line insertion regardless of gravity.
        local footer_row = self:_append_lines({ "" })
        ---@type pi.BashBlock
        self._bash_blocks[id] = {
            id = id,
            command = command,
            exclude_from_context = exclude_from_context == true,
            header_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, header_row, 0, {}),
            inner_offset = #cmd_lines,
            spinner_extmark = spinner_virt,
            end_extmark = vim.api.nvim_buf_set_extmark(
                self._buf,
                ns,
                footer_row,
                0,
                { right_gravity = true, line_hl_group = "PiToolBody" }
            ),
            partial = "",
            partial_rendered = false,
            rendered_lines = 0,
            display_capped = false,
            finished = false,
        }

        -- Output that streamed in before the block existed lands now.
        self:_flush_stream_bash()
        self._bash_start_pending[id] = nil
        self:_update_status_extmark()
        self:_maybe_scroll()
    end)
end

--- Append a streamed output chunk to a bash block. Chunks accumulate and
--- are coalesced into one flush (see the stream flush machinery above); an
--- incomplete trailing line is kept as `partial` and rendered as a live line
--- until the next chunk completes it (TUI behavior).
---@param id string
---@param delta string
function History:on_bash_output(id, delta)
    if delta == "" then
        return
    end
    local block = self._bash_blocks[id]
    if (not block or block.finished) and not self._bash_start_pending[id] then
        return
    end
    local chunks = self._pending_bash[id]
    if chunks then
        chunks[#chunks + 1] = delta
    else
        self._pending_bash[id] = { delta }
    end
    self:_ensure_stream_timer()
end

--- Alias for on_bash_output matching the RPC event name.
---@param id string
---@param delta string
function History:on_bash_update(id, delta)
    self:on_bash_output(id, delta)
end

--- Render a coalesced output chunk into a bash block.
---@param block pi.BashBlock
---@param delta string
function History:_apply_bash_output(block, delta)
    -- Keep the raw text until it reaches the buffer: scanning at render time
    -- preserves SGR colours and lets a sequence split across chunks complete
    -- in `block.partial` instead of leaking its parameter bytes as text.
    local raw = delta:gsub("\r\n", "\n"):gsub("\r", "\n")
    local chunk_lines = vim.split(raw, "\n", { plain = true })

    -- Join the first piece onto the pending partial; the last piece is the
    -- new partial. Everything in between is a completed line.
    block.partial = block.partial .. chunk_lines[1]
    local completed = {} ---@type string[]
    if #chunk_lines > 1 then
        completed[1] = block.partial
        for i = 2, #chunk_lines - 1 do
            completed[#completed + 1] = chunk_lines[i]
        end
        block.partial = chunk_lines[#chunk_lines]
    end

    self:_bash_clear_partial(block)

    if #completed > 0 and not block.display_capped then
        local room = BASH_DISPLAY_MAX - block.rendered_lines
        if #completed > room then
            if room > 0 then
                local head = {}
                for i = 1, room do
                    head[i] = completed[i]
                end
                self:_bash_insert_output(block, head)
                block.rendered_lines = block.rendered_lines + room
            end
            block.display_capped = true
            self:_bash_insert_output(
                block,
                { "… output truncated in chat (showing first " .. BASH_DISPLAY_MAX .. " lines)" },
                "PiWarning"
            )
        else
            self:_bash_insert_output(block, completed)
            block.rendered_lines = block.rendered_lines + #completed
        end
    end

    if block.partial ~= "" and not block.display_capped then
        self:_bash_insert_output(block, { block.partial })
        block.partial_rendered = true
    end

    self:_update_status_extmark()
    if self:_should_auto_scroll() then
        self:_scroll_to_bottom()
    end
end

--- Replace a bash block's output region with the final (backend-truncated)
--- output and render status lines. Called from on_bash_end when the response
--- carries authoritative output (truncated runs, display cap hit).
---@param block pi.BashBlock
---@param output string
---@param status_lines { text: string, hl: string }[]
function History:_bash_finalize_output(block, output, status_lines)
    local header_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.header_extmark, {})
    local end_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.end_extmark, {})
    if not header_pos[1] or not end_pos[1] then
        return
    end
    local start_row, footer_row = header_pos[1] + block.inner_offset, end_pos[1]
    if start_row > footer_row then
        return
    end

    local raw_output = type(output) == "string" and output or ""
    local out_lines = vim.split(raw_output, "\n", { plain = true })
    -- Drop a single trailing empty line (commands usually end with \n).
    if #out_lines > 1 and out_lines[#out_lines] == "" then
        out_lines[#out_lines] = nil
    end
    local out_items = Ansi.scan(out_lines)
    local clean_out = {} ---@type string[]
    for i, item in ipairs(out_items) do
        clean_out[i] = item.text
    end

    local final = {} ---@type string[]
    for _, line in ipairs(clean_out) do
        final[#final + 1] = line
    end
    for _, status in ipairs(status_lines) do
        final[#final + 1] = sanitize_line(status.text)
    end

    vim.api.nvim_buf_clear_namespace(self._buf, ns, start_row, footer_row)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, start_row, footer_row, false, final)
    end)
    local status_start = #final - #status_lines + 1
    for i, line in ipairs(final) do
        local row = start_row + i - 1
        Tools.set_border(self, row, Tools.GLYPHS.INDENT)
        if #line > 0 then
            local hl = i >= status_start and status_lines[i - status_start + 1].hl or "PiBashOutput"
            vim.api.nvim_buf_set_extmark(self._buf, ns, row, 0, {
                end_col = #line,
                hl_group = hl,
                priority = 200,
            })
        end
    end
    Ansi.apply(self._buf, ns, start_row, out_items)
    block.partial_rendered = false
end

--- Complete a bash block: stop the spinner, apply authoritative output when
--- the run was truncated (or the display cap was hit), and render status.
--- `result` is the RPC BashResult (output/exitCode/cancelled/truncated/
--- fullOutputPath) or `{ error = "..." }` when the RPC call itself failed.
---@param id string
---@param result table
function History:on_bash_end(id, result)
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        self:_pop_text_batch()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        self:_flush_stream_bash() -- land pending output before finalizing
        local block = self._bash_blocks[id]
        if not block or block.finished then
            return
        end
        block.finished = true

        if block.spinner_extmark then
            pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.spinner_extmark)
            block.spinner_extmark = nil
        end

        local exit_code = result.exitCode
        local cancelled = result.cancelled == true
        local truncated = result.truncated == true
        local rpc_error = type(result.error) == "string" and result.error or nil

        -- Status lines rendered inside the output region (TUI shows them
        -- below the output, inside the block).
        local status_lines = {} ---@type { text: string, hl: string }[]
        if rpc_error then
            status_lines[#status_lines + 1] = { text = sanitize_line(rpc_error), hl = "PiToolError" }
        end
        if truncated then
            local warn = "Output truncated."
            if type(result.fullOutputPath) == "string" and result.fullOutputPath ~= "" then
                warn = warn .. " Full output: " .. sanitize_line(result.fullOutputPath)
            end
            status_lines[#status_lines + 1] = { text = warn, hl = "PiWarning" }
        end
        if cancelled then
            status_lines[#status_lines + 1] = { text = "(cancelled)", hl = "PiWarning" }
        elseif type(exit_code) == "number" and exit_code ~= 0 then
            status_lines[#status_lines + 1] = { text = "(exit " .. exit_code .. ")", hl = "PiToolError" }
        end

        local output = type(result.output) == "string" and result.output or nil
        if output and (truncated or block.display_capped or rpc_error) then
            -- Authoritative backend output replaces the streamed region (this
            -- also drops the in-flight cap note and any stale partial).
            self:_bash_finalize_output(block, output, status_lines)
            status_lines = {}
        else
            -- Keep streamed lines; drop a dangling partial only when the
            -- response disagrees with it (rpc error path).
            if rpc_error then
                self:_bash_clear_partial(block)
            end
            for _, status in ipairs(status_lines) do
                self:_bash_insert_output(block, { status.text }, status.hl)
            end
        end

        self._needs_breathing_line = true
        self:_update_status_extmark()
        if self:_should_auto_scroll() then
            self:_scroll_to_bottom()
        end
    end)
end

--- Render a completed bash execution from session replay (bashExecution msg).
---@param msg table
function History:on_bash_replay(msg)
    self._bash_replay_counter = self._bash_replay_counter + 1
    local id = "replay:bash:" .. self._bash_replay_counter
    local command = type(msg.command) == "string" and msg.command or ""
    self:on_bash_start(id, command, msg.excludeFromContext == true)
    local output = type(msg.output) == "string" and msg.output or ""
    if output ~= "" then
        self:on_bash_output(id, output)
    end
    self:on_bash_end(id, {
        output = output,
        exitCode = msg.exitCode,
        cancelled = msg.cancelled == true,
        truncated = msg.truncated == true,
        fullOutputPath = msg.fullOutputPath,
    })
end

--- `unmeasured` marks a replayed block without timing data; `replay` carries
--- assistant-message timing bounds (epoch ms).
---@param opts? { unmeasured?: boolean, replay?: boolean, started_at?: number, ended_at?: number }
function History:on_thinking_start(opts)
    local replay = opts ~= nil and opts.replay == true
    local started_at = opts and opts.started_at
    local ended_at = opts and opts.ended_at
    -- Set synchronously so thinking deltas accumulate (and on_thinking_end's
    -- fast path stays correct) before this scheduled callback runs. The
    -- generation tags queued deltas with their block so back-to-back
    -- dispatches (session replay) can't leak one block's thinking into the
    -- previous block's accumulator.
    self._thinking_gen = self._thinking_gen + 1
    local gen = self._thinking_gen
    self._thinking_requested = gen
    if opts and opts.unmeasured then
        self._unmeasured_thinking[gen] = true
    end
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        if self._thinking_requested == gen then
            self._thinking_requested = nil
        end
        -- Land pending text before anchoring the block relative to the last line.
        self:_pop_text_batch()
        self:_drop_prose_tail()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            self._pending_thinking[gen] = nil
            return
        end
        -- Grouped render: the thinking block is a run member.
        local run ---@type pi.HistoryRun?
        local member ---@type pi.HistoryRunMember?
        -- Scheme C backfill: this thinking trails the text of the SAME
        -- assistant message, which already sealed its run when the text
        -- landed (_pop_text_batch above). Opening a fresh run here would
        -- strand an orphan summary row after the prose, so defer to the
        -- just-sealed run instead: no new row, no count yet -- the count
        -- lands only at thinking_end, and only for non-empty text (an
        -- empty trailing block, e.g. signature only, vanishes entirely).
        -- Replay never backfills, and on_agent_start clears the pointer
        -- so the NEXT message's thinking opens its own run.
        local backfill_run ---@type pi.HistoryRun?
        if self:_grouped() then
            if self._run == nil and self._last_sealed_run ~= nil and not replay then
                backfill_run = self._last_sealed_run
            else
                if replay then
                    run = self:_run_open({ replay = true })
                else
                    run = self:_run_open()
                end
                run.steps = run.steps + 1
                run.thoughts = run.thoughts + 1
                member = { type = "thinking", run = run }
                run.members[#run.members + 1] = member
                if replay then
                    if run.replay then
                        self:_run_note_replay_timing(run, started_at, ended_at)
                    end
                elseif not run.replay then
                    run.t0 = run.t0 or (vim.uv.hrtime() / 1e9)
                end
                run.active_thinking = true
                self._active_thinking_run = run
            end
        end
        if backfill_run then
            -- Trail-of-text thinking: keep the accumulator out of the buffer
            -- entirely (anchor nil, no header row) whatever _show_thinking
            -- says, so no ["", header] rows land after the prose. Deltas
            -- still accumulate via _flush_stream_thinking, and
            -- on_thinking_end settles the count. Known gap (accepted):
            -- non-empty trailing thinking is not rendered as a member
            -- block; only its count backfills the sealed run. An empty
            -- trailing block likewise leaves no header row in either
            -- _show_thinking mode.
            self._is_thinking = true
            self:_emit_status()
            local measured = not self._unmeasured_thinking[gen]
            self._unmeasured_thinking[gen] = nil
            self._thinking_accum = {
                lines = { "" },
                gen = gen,
                measured = measured,
                anchor = nil,
                start_time = vim.uv.hrtime() / 1e9,
                buf_lines = 0,
                leading_blank = true,
                backfill_run = backfill_run,
            }
            self:_flush_stream_thinking()
            self:_update_status_extmark()
            return
        end
        if run and self:_run_defers_render(run) then
            -- Collapsed run: keep the streaming accumulator out of the buffer;
            -- the block is rendered when the user expands the run.
            self._is_thinking = true
            self:_emit_status()
            local measured = not self._unmeasured_thinking[gen]
            self._unmeasured_thinking[gen] = nil
            self._thinking_accum = {
                lines = { "" },
                gen = gen,
                measured = measured,
                anchor = nil,
                start_time = vim.uv.hrtime() / 1e9,
                buf_lines = 0,
                leading_blank = true,
                member = member,
            }
            local anchor_row = self:_content_end_row()
            self:_open_agent_segment(anchor_row)
            if not self._agent_text_start_row then
                self._agent_text_start_row = anchor_row
            end
            if not self._segment_start_row then
                self._segment_start_row = anchor_row
            end
            self:_flush_stream_thinking()
            self:_run_render_summary(run)
            self:_update_status_extmark()
            return
        end
        local function render()
            self._is_thinking = true
            self:_emit_status()
            local measured = not self._unmeasured_thinking[gen]
            self._unmeasured_thinking[gen] = nil
            local label = sanitize_line(Config.options.labels.thinking)
            local last_line = self:_content_end_row()
            local last_text = vim.api.nvim_buf_get_lines(self._buf, last_line, last_line + 1, false)[1] or ""
            -- Read the tight hint only when a visible block is actually
            -- rendered: hidden thinking decides no leading blank and leaves the
            -- caption for the next visible block.
            local tight = false
            if self._show_thinking then
                tight = self:_caption_ends_content()
            end
            -- The thinking block is placed as [blank breathing line, header]. Anchor
            -- it after all existing content so it renders in stream order. Normally
            -- the buffer ends with a blank breathing line, so anchor there and insert
            -- before it (that blank then stays after the header). Inline tools (and
            -- any content that doesn't end in a blank) leave the last line as real
            -- content; anchoring there would insert the block *before* that content
            -- and push it down, reordering the turn (thinking rendered before the
            -- tool). Anchor just past the last line in that case so the block lands
            -- at the end, where it belongs.
            local anchor_row = last_text == "" and last_line or (last_line + 1)
            local anchor = vim.api.nvim_buf_set_extmark(self._buf, ns, anchor_row, 0, {
                right_gravity = false,
            })
            self._thinking_accum = {
                lines = { "" },
                gen = gen,
                measured = measured,
                anchor = anchor,
                start_time = vim.uv.hrtime() / 1e9,
                buf_lines = 0,
                leading_blank = not tight,
            }
            if self._show_thinking then
                -- Single-line presentation: a blank breathing line + one header line.
                -- The streaming preview is drawn as end-of-line virtual text on the
                -- header (a rolling tail window), so thinking never grows vertically.
                local header_offset = tight and 0 or 1
                local header_text = label .. " Thinking…"
                local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, anchor, {})
                local row = pos[1]
                -- Trailing margin: leave exactly one blank line after the header
                -- and set the breathing-line flag, mirroring how a tool block ends
                -- (blank footer + _needs_breathing_line). The next text delta then
                -- prepends a newline (_render_text_deltas) so exactly one blank of
                -- separation remains, while a following tool/bash block sees the
                -- blank last line and adds none of its own. Previously the block
                -- left two blanks and relied on the next text delta reusing one; a
                -- following tool block reused none, leaving a two-line gap (#48).
                -- When the buffer already ended in a breathing blank, that blank is
                -- the one trailing line (insert none); after real content (e.g. an
                -- inline tool) we insert it.
                local margin = last_text == "" and 0 or 1
                local block = tight and { header_text } or { "", header_text }
                for _ = 1, margin do
                    block[#block + 1] = ""
                end
                self:_with_modifiable(function()
                    vim.api.nvim_buf_set_lines(self._buf, row, row, false, block)
                end)
                self:_apply_thinking_hl(row + header_offset, 1)
                self._needs_breathing_line = true
                self._thinking_accum.buf_lines = #block
                self._thinking_accum.header_text = header_text
                if self:_grouped() then
                    self:_open_agent_segment(row + header_offset)
                    if not self._agent_text_start_row then
                        self._agent_text_start_row = row + header_offset
                    end
                end
            elseif self:_grouped() then
                -- Thinking is hidden: no header row is inserted, so the segment
                -- opens at the accumulator's anchor row.
                local anchor_pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, anchor, {})
                self:_open_agent_segment(anchor_pos[1])
                if not self._agent_text_start_row then
                    self._agent_text_start_row = anchor_pos[1]
                end
            end
            -- Deltas that arrived before the accumulator existed land now.
            self:_flush_stream_thinking()
            self:_update_status_extmark()
            self:_maybe_scroll()
        end
        if run then
            self:_with_run(run, render)
        else
            render()
        end
    end)
end

---@param delta string
function History:on_thinking_delta(delta)
    -- Attribute the delta to the newest dispatched thinking block: a queued
    -- start generation wins over the active accumulator, because a later
    -- start dispatch means the earlier block stopped receiving deltas.
    local gen = self._thinking_requested or (self._thinking_accum and self._thinking_accum.gen)
    if not gen then
        return
    end
    local chunks = self._pending_thinking[gen]
    if chunks then
        chunks[#chunks + 1] = delta
    else
        self._pending_thinking[gen] = { delta }
    end
    self:_ensure_stream_timer()
end

function History:on_thinking_end()
    -- Fast path: the session manager calls this before every text_delta;
    -- stay synchronous (no vim.schedule) when no thinking block is active.
    if not self._thinking_accum and not self._thinking_requested then
        return
    end
    self:_finish_loop_stream(false)
    self:_seal_stream_text()
    vim.schedule(function()
        -- Text sealed before thinking_end renders first; the block freeze
        -- below rewrites only its own header row, preserving order.
        self:_pop_text_batch()
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        -- Grouped render: the block being frozen belongs to this run.
        local run = self._active_thinking_run
        self._active_thinking_run = nil
        if not self:_grouped() then
            run = nil
        end
        if run then
            run.active_thinking = false
        end
        -- Scheme C: trailing thinking that backfilled the just-sealed run
        -- never opened a row of its own. Land its deltas, then settle here:
        -- non-empty text counts into the sealed run (its summary row is
        -- rewritten in place via its extmark); empty text (signature-only
        -- tail) leaves no block, no count and no row at all.
        if self._thinking_accum and self._thinking_accum.backfill_run then
            self:_flush_stream_thinking()
            local sealed_run = self._thinking_accum.backfill_run
            local nonempty = Text.thinking_flat(self._thinking_accum.lines) ~= ""
            self._thinking_accum = nil
            self._is_thinking = false
            self:_emit_status()
            if nonempty then
                assert(sealed_run ~= nil)
                sealed_run.steps = sealed_run.steps + 1
                sealed_run.thoughts = sealed_run.thoughts + 1
                self:_run_render_summary(sealed_run)
            end
            self:_update_status_extmark()
            return
        end
        if run and self:_run_defers_render(run) then
            -- Collapsed run: freeze the thinking member data without rendering;
            -- the block is materialized on expand.
            self:_flush_stream_thinking()
            local accum = self._thinking_accum
            -- A run whose ONLY member is this empty thinking block (e.g. a
            -- signature-only block) stays live until the seal, then is
            -- discarded there (see `_run_seal`), so an empty-only turn
            -- renders no run row once finished. Flag it and stop here:
            -- no member is frozen.
            if
                accum
                and #run.members == 1
                and run.members[1] == accum.member
                and Text.thinking_flat(accum.lines) == ""
            then
                run.empty_thinking_only = true
                self._thinking_accum = nil
                self._is_thinking = false
                self:_emit_status()
                self:_run_render_summary(run)
                self:_update_status_extmark()
                return
            end
            if accum then
                self._is_thinking = false
                self:_emit_status()
                local header = thinking_header(accum.measured, accum.start_time)
                local member = accum.member
                if member then
                    member.thinking = {
                        header = header,
                        lines = accum.lines,
                        text = table.concat(accum.lines, "\n"),
                        visible = self._show_thinking,
                        expanded = false,
                    }
                    member.finished = true
                end
                self._thinking_accum = nil
                self:_update_status_extmark()
            end
            self:_run_render_summary(run)
            return
        end
        -- Visible freeze path: same sole-empty-member flag as the
        -- collapsed branch above (an expanded-startup run renders its
        -- thinking header live; the rows stay until the seal discards
        -- the whole run).
        if
            run
            and self._thinking_accum
            and run.steps == 1
            and run.thoughts == 1
            and #run.members == 1
            and run.members[1].type == "thinking"
        then
            self:_flush_stream_thinking()
            if self._thinking_accum and Text.thinking_flat(self._thinking_accum.lines) == "" then
                local virt_id = self._thinking_accum.virt_id
                if virt_id then
                    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, virt_id)
                end
                run.empty_thinking_only = true
                self._thinking_accum = nil
                self._is_thinking = false
                self:_emit_status()
                self:_run_render_summary(run)
                self:_update_status_extmark()
                return
            end
        end
        -- Classic mode only: an empty (signature-only) thinking block must
        -- leave no header row, blank spacing or block record behind.
        -- `_show_thinking` false already renders nothing and registers a
        -- hidden block; the grouped paths above cover run members.
        if not run then
            self:_flush_stream_thinking()
            local accum = self._thinking_accum
            if accum and self._show_thinking and Text.thinking_flat(accum.lines) == "" then
                if accum.virt_id then
                    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, accum.virt_id)
                end
                -- Undo the rows `on_thinking_start` inserted at the anchor: at
                -- the buffer end the anchor sits on the trailing blank that
                -- preceded this block, so deleting the block's own `buf_lines`
                -- rows from the anchor leaves that blank (and any preceding
                -- content) exactly as it was. `buf_lines` is 0 when no header
                -- was inserted. Delete the rows BEFORE the anchor extmark:
                -- `_remove_thinking_block` locates them through it.
                local buf_lines = accum.buf_lines or 0
                if buf_lines > 0 and accum.anchor then
                    self:_remove_thinking_block(buf_lines, accum.anchor)
                end
                if accum.anchor then
                    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, accum.anchor)
                end
                self._needs_breathing_line = false
                self._thinking_accum = nil
                self:_update_status_extmark()
                return
            end
        end
        local function render()
            -- Land queued thinking deltas before freezing the block.
            self:_flush_stream_thinking()
            if not self._thinking_accum then
                return
            end
            self._is_thinking = false
            self:_emit_status()
            -- Replayed blocks carry no timing data (the session file stores
            -- none), so a live-measured duration would always read 0s; show a
            -- bare label instead of a fabricated one (see `thinking_header`).
            local header = thinking_header(self._thinking_accum.measured, self._thinking_accum.start_time)

            local visible = self._show_thinking
            local line_count

            local virt_id = self._thinking_accum.virt_id
            -- Delete streaming preview extmark before replacing the header line;
            -- otherwise gravity causes it to drift to the wrong row.
            if virt_id then
                pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, virt_id)
                virt_id = nil
            end
            -- The anchor can be gone (e.g. the buffer was cleared/rebuilt while
            -- this block was streaming); pos[1] is then nil and the block must be
            -- recorded as an empty one instead of indexing a missing row.
            local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, self._thinking_accum.anchor, {})
            local leading_blank = self._thinking_accum.leading_blank ~= false
            if visible and pos[1] then
                local header_row = pos[1] + (leading_blank and 1 or 0)
                local label = sanitize_line(Config.options.labels.thinking)
                local header_text = label .. " " .. header
                self:_with_modifiable(function()
                    vim.api.nvim_buf_set_lines(self._buf, header_row, header_row + 1, false, { header_text })
                end)
                self:_apply_thinking_hl(header_row, 1)
                -- Freeze the rolling preview into a static head summary.
                local flat = sanitize_line(Text.thinking_flat(self._thinking_accum.lines))
                local pw = self:_thinking_preview_width(header_text)
                virt_id = self:_set_thinking_preview(header_row, Text.thinking_head(flat, pw), virt_id)
                line_count = leading_blank and 2 or 1
            else
                line_count = 0
            end

            self._thinking_blocks[#self._thinking_blocks + 1] = {
                header = header,
                lines = self._thinking_accum.lines,
                anchor = self._thinking_accum.anchor,
                line_count = line_count,
                visible = visible,
                expanded = false,
                leading_blank = leading_blank,
                virt_id = virt_id,
                run = run,
            }
            self._thinking_accum = nil
            self:_update_status_extmark()
        end
        if run then
            self:_with_run(run, render)
        else
            render()
        end
    end)
end

function History:toggle_thinking()
    vim.schedule(function()
        self._show_thinking = not self._show_thinking
        if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
            return
        end
        for _, block in ipairs(self._thinking_blocks) do
            if self._show_thinking and not block.visible then
                -- Show as single-line header + preview (not expanded)
                local label = sanitize_line(Config.options.labels.thinking)
                local header_text = label .. " " .. block.header
                local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.anchor, {})
                local row = pos[1]
                if row then
                    local leading_blank = block.leading_blank ~= false
                    local header_offset = leading_blank and 1 or 0
                    local shown = leading_blank and { "", header_text } or { header_text }
                    self:_with_modifiable(function()
                        vim.api.nvim_buf_set_lines(self._buf, row, row, false, shown)
                    end)
                    self:_apply_thinking_hl(row + header_offset, 1)
                    local flat = sanitize_line(Text.thinking_flat(block.lines))
                    local pw = self:_thinking_preview_width(header_text)
                    block.virt_id =
                        self:_set_thinking_preview(row + header_offset, Text.thinking_head(flat, pw), block.virt_id)
                    block.line_count = leading_blank and 2 or 1
                    block.visible = true
                    block.expanded = false
                end
            elseif not self._show_thinking and block.visible then
                self:_remove_thinking_block(block.line_count, block.anchor)
                if block.virt_id then
                    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.virt_id)
                    block.virt_id = nil
                end
                block.visible = false
                block.expanded = false
            end
        end
    end)
end

--- Toggle expand/collapse for the thinking block under the cursor.
---@return boolean toggled
function History:toggle_thinking_block()
    local win = self:win()
    if not win then
        return false
    end
    local cursor_row = vim.api.nvim_win_get_cursor(win)[1] - 1

    for _, block in ipairs(self._thinking_blocks) do
        if not block.visible then
            goto continue
        end
        local pos = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.anchor, {})
        local anchor_row = pos[1]
        if not anchor_row then
            goto continue
        end
        local block_start = anchor_row
        local block_end = anchor_row + block.line_count - 1
        if cursor_row >= block_start and cursor_row <= block_end then
            if block.expanded then
                -- Collapse: replace multi-line with single-line + preview
                local label = sanitize_line(Config.options.labels.thinking)
                local header_text = label .. " " .. block.header
                local header_offset = block.leading_blank == false and 0 or 1
                local collapsed = block.leading_blank == false and { header_text } or { "", header_text }
                self:_with_modifiable(function()
                    vim.api.nvim_buf_set_lines(self._buf, anchor_row, anchor_row + block.line_count, false, collapsed)
                end)
                self:_apply_thinking_hl(anchor_row + header_offset, 1)
                local flat = sanitize_line(Text.thinking_flat(block.lines))
                local pw = self:_thinking_preview_width(header_text)
                block.virt_id =
                    self:_set_thinking_preview(anchor_row + header_offset, Text.thinking_head(flat, pw), block.virt_id)
                block.line_count = block.leading_blank == false and 1 or 2
                block.expanded = false
            else
                -- Expand: replace single-line with multi-line block
                if block.virt_id then
                    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, block.virt_id)
                    block.virt_id = nil
                end
                local header_offset = block.leading_blank == false and 0 or 1
                local block_lines = self:_build_thinking_block(block.header, block.lines, block.leading_blank)
                self:_with_modifiable(function()
                    vim.api.nvim_buf_set_lines(self._buf, anchor_row, anchor_row + block.line_count, false, block_lines)
                end)
                self:_apply_thinking_hl(anchor_row + header_offset, #block_lines - 1 - header_offset)
                block.line_count = #block_lines
                block.expanded = true
            end
            self:_run_refresh_expanded(block.run)
            return true
        end
        ::continue::
    end
    return false
end

---@return boolean
function History:has_conversation_content()
    return self._has_conversation_content
end

--- Show a placeholder message (virtual text) on the history buffer.
--- Replaces any existing placeholder.
---@param virt_lines table[] virt_lines spec for nvim_buf_set_extmark
---@param opts? { force?: boolean, mode?: "loading" }
function History:set_placeholder(virt_lines, opts)
    self:clear_placeholder()
    if not (opts and opts.force) then
        local line_count = vim.api.nvim_buf_line_count(self._buf)
        if line_count ~= 1 then
            return
        end
        local first = vim.api.nvim_buf_get_lines(self._buf, 0, 1, false)[1]
        if first ~= "" then
            return
        end
    end
    self._placeholder_extmark = vim.api.nvim_buf_set_extmark(self._buf, ns, 0, 0, {
        virt_lines = virt_lines,
    })
    self._placeholder_mode = opts and opts.mode or nil
end

---@param virt_lines table[]
function History:show_loading_placeholder(virt_lines)
    self:set_placeholder(virt_lines, { mode = "loading" })
end

--- Remove the placeholder message if present.
function History:clear_placeholder()
    if not self._placeholder_extmark then
        self._placeholder_mode = nil
        return
    end
    pcall(vim.api.nvim_buf_del_extmark, self._buf, ns, self._placeholder_extmark)
    self._placeholder_extmark = nil
    self._placeholder_mode = nil
end

--- Add a message to the pending queue (displayed as real lines at the bottom).
---@param queue_type "steer"|"follow_up"
---@param display_text string raw user text (for display)
---@param expanded_text string expanded text (for matching on delivery)
---@param image_count? integer
---@param images? table[] RPC image payloads, cached for re-enqueue after a sibling is deleted
function History:add_pending_queue_entry(queue_type, display_text, expanded_text, image_count, images)
    self._pending_queue[#self._pending_queue + 1] = {
        queue_type = queue_type,
        text = display_text,
        expanded_text = expanded_text,
        image_count = image_count,
        images = images,
    }
    self:_update_status_extmark()
    self:_emit_queue_count()
    if self:_should_auto_scroll() then
        self:_scroll_to_bottom()
    end
end

--- Remove the first pending queue entry whose expanded_text matches.
--- Called when `message_start` arrives for a delivered steering/follow-up message.
---@param text string the user message text from the event
---@return pi.PendingQueueEntry? entry the removed entry, or nil if not found
function History:remove_pending_queue_entry(text)
    for i, entry in ipairs(self._pending_queue) do
        if entry.expanded_text == text then
            table.remove(self._pending_queue, i)
            self:_update_status_extmark()
            self:_emit_queue_count()
            return entry
        end
    end
    -- Vision-transformed deliveries grow the text (description marker
    -- appended), so exact matching misses; fall back to prefix matching.
    for i, entry in ipairs(self._pending_queue) do
        local expanded = entry.expanded_text
        if expanded ~= "" and text:sub(1, #expanded) == expanded then
            table.remove(self._pending_queue, i)
            self:_update_status_extmark()
            self:_emit_queue_count()
            return entry
        end
    end
    return nil
end

--- Get a shallow copy of pending queue entries.
---@return pi.PendingQueueEntry[]
function History:get_pending_queue()
    return { unpack(self._pending_queue) }
end

---@class pi.VisionPending
---@field text string
---@field image_count integer?
---@field model string

--- Show or clear the preview row indicating that the vision fallback is
--- rewriting the latest submission (images being described).
---@param entry pi.VisionPending?
function History:set_vision_pending(entry)
    self._vision_pending = entry
    self:_update_status_extmark()
    if entry and self:_should_auto_scroll() then
        self:_scroll_to_bottom()
    end
end

--- Render a vision description as a completed synthetic tool block below the
--- user message. Reuses the tool-block machinery (borders, highlights,
--- auto-collapse, toggle) so it behaves like any other block.
---@param model_ref string
---@param description string
function History:add_vision_block(model_ref, description)
    self._vision_block_seq = self._vision_block_seq + 1
    local block_id = "vision-" .. self._vision_block_seq
    self:on_tool_start("vision", block_id, { model = model_ref })
    self:on_tool_end("vision", block_id, { content = { { type = "text", text = description } } }, false)
end

--- Clear all pending queue entries.
function History:clear_pending_queue()
    if #self._pending_queue == 0 then
        return
    end
    self._pending_queue = {}
    self:_update_status_extmark()
    self:_emit_queue_count()
end

--- Reconcile the pending queue with pi's authoritative queue state
--- (payload of a `queue_update` event).
---
--- Entries present in the payload but missing locally are synthesized
--- (the payload text serves as both display and expanded text); this covers
--- messages queued from outside the plugin (e.g. extensions).
---
--- Local entries missing from the payload are NOT removed while `active`
--- (agent streaming or compacting): they are either mid-delivery (pi emits
--- queue_update right before the delivering message_start) or about to be
--- flushed into history by on_agent_end (abort clears pi's queues first).
--- Removing them here would break both flows. When idle, however, no
--- delivery can arrive anymore, so unmatched entries are ghosts and are
--- swept.
---@param steering_texts string[]
---@param followup_texts string[]
---@param active boolean true while the agent is streaming or compacting
function History:sync_pending_queue(steering_texts, followup_texts, active)
    ---@param texts any
    ---@return string[]
    local function normalize(texts)
        local out = {}
        if type(texts) == "table" then
            for _, text in ipairs(texts) do
                if type(text) == "string" then
                    out[#out + 1] = text
                end
            end
        end
        return out
    end
    steering_texts = normalize(steering_texts)
    followup_texts = normalize(followup_texts)

    -- Remaining unmatched payload copies per (queue_type, text).
    ---@type table<string, integer>
    local payload_counts = {}
    local function count_payload(queue_type, texts)
        for _, text in ipairs(texts) do
            local key = queue_type .. "\0" .. text
            payload_counts[key] = (payload_counts[key] or 0) + 1
        end
    end
    count_payload("steer", steering_texts)
    count_payload("follow_up", followup_texts)

    -- Keep locally tracked entries that pi still holds (consuming one payload
    -- copy each). While active, keep the rest too — their removal is handled
    -- by message_start (delivery) or on_agent_end (abort flush).
    local kept = {}
    local swept = false
    for _, entry in ipairs(self._pending_queue) do
        local key = entry.queue_type .. "\0" .. entry.expanded_text
        if (payload_counts[key] or 0) > 0 then
            payload_counts[key] = payload_counts[key] - 1
            kept[#kept + 1] = entry
        elseif active then
            kept[#kept + 1] = entry
        else
            swept = true
        end
    end
    if swept then
        self._pending_queue = kept
        self:_update_status_extmark()
        self:_emit_queue_count()
    end

    -- Synthesize entries for payload items the plugin never saw.
    local function add_missing(queue_type, texts)
        for _, text in ipairs(texts) do
            local key = queue_type .. "\0" .. text
            if (payload_counts[key] or 0) > 0 then
                payload_counts[key] = payload_counts[key] - 1
                self:add_pending_queue_entry(queue_type, text, text)
            end
        end
    end
    add_missing("steer", steering_texts)
    add_missing("follow_up", followup_texts)
end

function History:clear()
    -- Stop timers before the buffer guard: a wiped buffer must not leave a
    -- ticking spinner (or a queued stream flush) behind.
    if self._spinner_timer then
        self._spinner_timer:stop()
        self._spinner_timer:close()
        self._spinner_timer = nil
    end
    if self._stream_timer then
        self._stream_timer:stop()
        self._stream_timer:close()
        self._stream_timer = nil
    end
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    self._pending_stream_text = nil
    self._ansi_text_tail = ""
    self._ansi_helper_tail = ""
    self._loop_self_paced = false
    self._loop_stream_pending = ""
    self._loop_stream_marker_count = 0
    self._pending_thinking = {}
    self._pending_bash = {}
    self._pending_tool_updates = {}
    self._bash_start_pending = {}
    self._tool_start_pending = {}
    self._text_batches = { { deltas = {} } } -- invariant: always ends with one open batch
    self._structural_inflight = 0
    self._thinking_requested = nil
    self:_clear_status_virt_lines()
    self._status_text = nil
    self._status_extmark_id = nil
    self._pending_queue = {}
    self._pending_queue_extmark_id = nil
    self._pending_block_extmark = nil
    self._thinking_accum = nil
    self._unmeasured_thinking = {}
    self._thinking_blocks = {}
    self._tool_blocks = {}
    self._bash_blocks = {}
    self._bash_replay_counter = 0
    self._compaction_blocks = {}
    self._blocks_expanded = false
    self._has_conversation_content = false
    self._startup_block_line_count = 0
    self._startup_block_expanded = Config.options.expand_startup_details
    self._startup_block_expanded_lines = nil
    self._startup_block_expanded_marks = nil
    self._startup_block_compact_lines = nil
    self._startup_block_compact_marks = nil
    self._startup_timestamp = nil
    self._startup_sections = {}
    self._startup_loaded = false
    self._startup_errors = {}
    self:clear_placeholder()
    self._placeholder_mode = nil
    self._agent_text_start_row = nil
    self._agent_label_rendered = false
    self._caption = nil
    self._pending_agent_segment = false
    self._segment_start_row = nil
    self._run = nil
    self._runs = {}
    self._active_thinking_run = nil
    self._last_sealed_run = nil
    self._agent_text_chunks = nil
    self._prose_tail = nil
    self._current_turn_first_agent_response_extmark_id = nil
    self._current_turn_last_agent_response_extmark_id = nil
    self._turn_anchors = {}
    self._user_blocks = {}
    self._entries = {}
    self._loop_event_seen = {}
    self._loop_cards = {}
    vim.api.nvim_buf_clear_namespace(self._buf, ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(self._buf, align_ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(self._buf, turn_ns, 0, -1)
    vim.api.nvim_buf_clear_namespace(self._buf, entry_ns, 0, -1)
    self:_with_modifiable(function()
        vim.api.nvim_buf_set_lines(self._buf, 0, -1, false, { "" })
    end)
    self:_emit_status()
    self:_emit_queue_count()
end

-- ---------------------------------------------------------------------------
-- Workspace cwd
-- ---------------------------------------------------------------------------

--- Point this history at the workspace cwd of its session. Tool paths are
--- displayed relative to it (see `pi.path`) and relative paths are resolved
--- against it, which matters when the session cwd differs from Neovim's (a
--- sub-agent's worktree, a resumed session).
---@param cwd string?
function History:set_cwd(cwd)
    self._cwd = (type(cwd) == "string" and cwd ~= "") and cwd or nil
end

-- ---------------------------------------------------------------------------
-- Open file under cursor
-- ---------------------------------------------------------------------------

--- Resolve a path candidate to an absolute path when it exists as a file.
--- Relative candidates are tried against the session cwd first, then Neovim's
--- cwd (a `@mention` is workspace-relative; a stale session cwd must not make a
--- working path unresolvable).
---@param candidate string
---@return string?
function History:_resolve_file(candidate)
    if candidate == "" then
        return nil
    end
    local seen = {}
    local bases = {}
    if self._cwd then
        bases[#bases + 1] = self._cwd
    end
    bases[#bases + 1] = vim.fn.getcwd()
    for _, base in ipairs(bases) do
        local abs = Path.resolve(candidate, base)
        if abs ~= "" and not seen[abs] then
            seen[abs] = true
            local stat = vim.uv.fs_stat(abs)
            if stat and stat.type == "file" then
                return abs
            end
        end
    end
    return nil
end

--- Extract a file path (and optional line number) from a history line. Handles
--- @mentions (with optional #L<start>), path:line suffixes, and bare paths
--- (tool body lines contain exactly the path).
---@param line string
---@return string? path
---@return integer? lnum
local function extract_path(line)
    local trimmed = vim.trim(line)
    if trimmed == "" then
        return nil, nil
    end

    -- @mention with #L<start>[-<end>]
    local mention, lnum = trimmed:match("@(%S-)#L(%d+)")
    if mention and mention ~= "" then
        return mention, tonumber(lnum)
    end

    -- @mention without a line range
    local m = trimmed:match("@(%S+)")
    if m then
        m = m:gsub("[.,;:)]+$", "")
        return m, nil
    end

    -- bare path with a :<line> suffix
    local p, ln = trimmed:match("^(%S+):(%d+)$")
    if p then
        return p, tonumber(ln)
    end

    -- bash truncation notice: `Output truncated. Full output: /tmp/…`
    local full = trimmed:match("Full output:%s*(%S+)")
    if full and full ~= "" then
        return full, nil
    end

    -- whole line as a path
    return trimmed, nil
end

--- Path argument of the tool block covering `row` (0-indexed), when that block
--- carries one. Display shortening must never break `gf`: the inline `read`
--- line shows a bare file name, and an absolute path is rendered relative to
--- the session cwd — neither is reliably recoverable from the rendered text, so
--- the block's own arguments are the source of truth.
---@param row integer 0-indexed
---@return string? path
function History:_tool_block_path_at_row(row)
    local found ---@type string?
    local found_span = math.huge
    for _, block in pairs(self._tool_blocks) do
        local input = block.tool_input
        local path = type(input) == "table" and (input.path or input.file_path) or nil
        if type(path) == "string" and path ~= "" and block.icon_extmark then
            local header = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.icon_extmark, {})[1]
            if header then
                -- Inline tools (read) are a single row with no end anchor.
                local footer = header
                if block.end_extmark then
                    footer = vim.api.nvim_buf_get_extmark_by_id(self._buf, ns, block.end_extmark, {})[1] or header
                end
                local span = footer - header
                if row >= header and row <= footer and span < found_span then
                    found, found_span = path, span
                end
            end
        end
    end
    if found then
        return found
    end
    -- A collapsed grouped run has only stub blocks: resolve a pinned file row
    -- through the per-file ledger map (row offset 0 = first inner row).
    for _, run in ipairs(self._runs) do
        if run.hidden and run.pinned_paths then
            local summary_row = self:_run_summary_row(run)
            local end_row = self:_run_end_row(run)
            if summary_row and end_row and summary_row < row and row <= end_row then
                local path = run.pinned_paths[row - summary_row - 1]
                if path then
                    return path
                end
            end
        end
    end
    return nil
end

local PI_PANEL_FILETYPES = {
    [Ft.history] = true,
    [Ft.prompt] = true,
    [Ft.attachments] = true,
    [Ft.dialog] = true,
    [Ft.sessions] = true,
    [Ft.todo] = true,
    ["pi-tasks"] = true,
    ["pi-compactions"] = true,
}

--- Open the file referenced on the history line under the cursor, jumping to a
--- line when one is indicated. Returns true when a file was opened.
---
--- Viewing code must never cost the agent column width, so this either reuses
--- the tab's own code window (split layout: `full_tab = "never"`, or a tab
--- where the chat already shares the screen with a file) or opens the file in
--- its own new tab. It never splits the chat column to make room. A file opened
--- in a new tab is closed with `:q`; the agent's tab is one `gt` / `gT` away,
--- still running.
---@return boolean
function History:goto_path_at_cursor()
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return false
    end
    local win = self._win
    if not win or not vim.api.nvim_win_is_valid(win) then
        return false
    end
    local row = vim.api.nvim_win_get_cursor(win)[1]
    local line = vim.api.nvim_buf_get_lines(self._buf, row - 1, row, false)[1] or ""
    -- A tool block knows the path it was called with; the rendered line may be
    -- shortened (basename for `read`, workspace-relative for `edit`/`write`).
    -- Fall back to parsing the text, which is what covers prose and @mentions.
    local candidate, lnum
    local block_path = self:_tool_block_path_at_row(row - 1)
    if block_path then
        candidate = block_path
    else
        candidate, lnum = extract_path(line)
    end
    if not candidate then
        return false
    end
    local abs = self:_resolve_file(candidate)
    if not abs then
        return false
    end

    -- Reuse an existing non-π window in the current tab when the tab has one;
    -- skip windows with 'winfixbuf' enabled (π panels, the sessions list, or
    -- anything the user or another plugin pinned): :edit would fail there with
    -- E1513. Otherwise open a new tab rather than splitting the chat column.
    local target
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local b = vim.api.nvim_win_get_buf(w)
        if not PI_PANEL_FILETYPES[vim.bo[b].filetype] and not vim.wo[w].winfixbuf then
            target = w
            break
        end
    end
    if target then
        vim.api.nvim_set_current_win(target)
    else
        vim.cmd("tabnew")
    end
    vim.cmd("edit " .. vim.fn.fnameescape(abs))
    if lnum and lnum > 0 then
        pcall(vim.api.nvim_win_set_cursor, 0, { lnum, 0 })
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Copying: `gy` (configurable) / `:PiCopy`
--
-- What the cursor is on, as SOURCE text. The buffer is not a valid source for
-- that: markdown tables are rewritten into box art, user bodies carry a
-- two-space indent, an unclosed fence is auto-closed, and a collapsed tool
-- block keeps only its tail. Messages therefore keep the string they were
-- rendered from, anchored by an extmark in `entry_ns` so streaming inserts and
-- block toggles move the anchor with the row. Memory cost is one reference per
-- message plus the assistant text `on_agent_end` used to discard; nothing here
-- runs on the `setup()` path.
-- ---------------------------------------------------------------------------

---@param buf integer
---@param ns_id integer
---@param id? integer
---@return integer? row 0-indexed, nil when the mark is gone
local function extmark_row(buf, ns_id, id)
    if not id then
        return nil
    end
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, buf, ns_id, id, {})
    if not ok or not pos or not pos[1] then
        return nil
    end
    return pos[1]
end

---@param kind "user"|"assistant"
---@param label_row integer 0-indexed row of the message's label
---@param text? string raw message text (assistant text arrives at the next boundary)
---@param opts? { left_gravity?: boolean } a grouped label-less segment anchors the
---        row its content grows into, so its mark must stay on that row (see
---        `_open_agent_segment`); every other entry anchors a row that is already
---        final and keeps the default right gravity
function History:_register_entry(kind, label_row, text, opts)
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return
    end
    local anchor = vim.api.nvim_buf_set_extmark(self._buf, entry_ns, label_row, 0, {
        right_gravity = not (opts and opts.left_gravity),
    })
    self._entries[#self._entries + 1] = { kind = kind, anchor = anchor, text = text }
end

--- Hand a finished assistant message's text to the newest entry that is still
--- waiting for it. Called at the two boundaries a message can end at: the next
--- `on_agent_start` (no `on_agent_end` fires between two assistant messages of
--- one run) and `on_agent_end` itself. An empty reply — a turn that only made
--- tool calls — leaves its entry empty on purpose.
---@param text string
function History:_finish_agent_text(text)
    if not text or text == "" then
        return
    end
    -- The streamed text carries the render-time breathing newline before the
    -- first line and a trailing newline; neither is part of the message.
    text = text:gsub("^\n+", ""):gsub("%s+$", "")
    if text == "" then
        return
    end
    for i = #self._entries, 1, -1 do
        local entry = self._entries[i]
        if entry.kind == "assistant" then
            if not entry.text then
                entry.text = text
            end
            return
        end
    end
end

--- Messages in render order with their current row ranges, dropping entries
--- whose anchor died (buffer clear, a namespace wipe) the way `_live_turn_rows`
--- drops dead turn anchors.
---@return { entry: pi.HistoryEntry, start_row: integer, end_row: integer }[]
function History:_resolved_entries()
    local resolved = {}
    if not self._buf or not vim.api.nvim_buf_is_valid(self._buf) then
        return resolved
    end
    local kept = {}
    local order = 0
    for _, entry in ipairs(self._entries) do
        local row = extmark_row(self._buf, entry_ns, entry.anchor)
        if row then
            order = order + 1
            resolved[#resolved + 1] = { entry = entry, start_row = row, order = order }
            kept[#kept + 1] = entry
        end
    end
    if #kept ~= #self._entries then
        self._entries = kept
    end
    table.sort(resolved, function(a, b)
        if a.start_row ~= b.start_row then
            return a.start_row < b.start_row
        end
        -- Equal rows have no meaningful order of their own; insertion order is
        -- the deterministic stand-in (`table.sort` is not stable, and the row
        -- ownership below depends on the order).
        return a.order < b.order
    end)
    -- Two entries can still share a start row (an empty grouped segment opened
    -- on the row a later message's text grew into, or a re-anchor that collapsed
    -- a mark onto its neighbour). `end_row = next.start_row - 1` would give the
    -- first of the pair an empty range, so the LAST one owns the rows by luck —
    -- and if that one is the textless entry the whole block copies as nothing.
    -- Keep one entry per start row, preferring the one that carries text.
    local unique = {}
    for _, item in ipairs(resolved) do
        local prev = unique[#unique]
        if prev and prev.start_row == item.start_row then
            local prev_text = prev.entry.text or ""
            local item_text = item.entry.text or ""
            -- Prefer text over no text; between two text-bearing (or two empty)
            -- siblings the newer message owns the rows.
            if item_text ~= "" or prev_text == "" then
                unique[#unique] = item
            end
        else
            unique[#unique + 1] = item
        end
    end
    resolved = unique
    local last = vim.api.nvim_buf_line_count(self._buf) - 1
    for i, item in ipairs(resolved) do
        -- A message owns everything up to the next label: its prose, the tool /
        -- thinking blocks rendered inside it, and the turn's trailing blanks.
        item.end_row = (resolved[i + 1] and resolved[i + 1].start_row - 1) or last
    end
    return resolved
end

--- Source text of a tool block: its body, never the rendered header/footer
--- decoration. A collapsed block keeps the complete body in
--- `expanded_inner_lines` (the buffer holds only the folded tail).
---@param row integer 0-indexed
---@return pi.CopyTarget?
function History:_tool_target_at(row)
    for _, block in pairs(self._tool_blocks) do
        local header = extmark_row(self._buf, ns, block.icon_extmark)
        if header then
            local footer = extmark_row(self._buf, ns, block.end_extmark) or header
            if row >= header and row <= footer then
                local text
                if block.expanded_inner_lines then
                    text = table.concat(block.expanded_inner_lines, "\n")
                elseif footer > header then
                    text = table.concat(vim.api.nvim_buf_get_lines(self._buf, header + 1, footer, false), "\n")
                else
                    -- Inline tool (one row): the row is the whole block.
                    text = vim.api.nvim_buf_get_lines(self._buf, header, header + 1, false)[1] or ""
                end
                return { kind = "tool", text = text, start_row = header, end_row = footer }
            end
        end
    end
    return nil
end

--- Source text of a direct bash execution block: the command and its output as
--- rendered (`bash` blocks have no folded state, so the buffer rows are exact).
---@param row integer 0-indexed
---@return pi.CopyTarget?
function History:_bash_target_at(row)
    for _, block in pairs(self._bash_blocks) do
        local header = extmark_row(self._buf, ns, block.header_extmark)
        if header then
            local footer = extmark_row(self._buf, ns, block.end_extmark) or header
            if row >= header and row <= footer then
                local lines = vim.api.nvim_buf_get_lines(self._buf, header, footer, false)
                return { kind = "bash", text = table.concat(lines, "\n"), start_row = header, end_row = footer }
            end
        end
    end
    return nil
end

--- Source text of the thinking block under the row, from the message parts
--- (the buffer only ever holds a one-line head summary).
---@param row integer 0-indexed
---@return pi.CopyTarget?
function History:_thinking_target_at(row)
    for _, block in ipairs(self._thinking_blocks) do
        if block.visible and block.line_count > 0 then
            local anchor = extmark_row(self._buf, ns, block.anchor)
            if anchor and row >= anchor and row < anchor + block.line_count then
                return {
                    kind = "thinking",
                    text = Text.thinking_flat(block.lines),
                    start_row = anchor,
                    end_row = anchor + block.line_count - 1,
                }
            end
        end
    end
    return nil
end

--- Source text of the compaction summary under the row.
---@param row integer 0-indexed
---@return pi.CopyTarget?
function History:_compaction_target_at(row)
    for _, block in ipairs(self._compaction_blocks) do
        local anchor = extmark_row(self._buf, ns, block.anchor)
        if anchor and row >= anchor and row < anchor + block.line_count then
            return {
                kind = "compaction",
                text = block.summary or "",
                start_row = anchor,
                end_row = anchor + block.line_count - 1,
            }
        end
    end
    return nil
end

--- Source text of the run under the row: the member blocks that a `<Tab>`
--- would show, never the pinned rows or the summary line itself.
---@param row integer 0-indexed
---@return pi.CopyTarget?
function History:_run_target_at(row)
    for _, run in ipairs(self._runs) do
        local summary_row = self:_run_summary_row(run)
        if summary_row then
            local end_row = self:_run_end_row(run) or summary_row
            if row >= summary_row and row <= end_row then
                local lines
                if run.hidden and not run.has_snapshot then
                    if #run.members > 0 then
                        lines = self:_run_scratch_replay(run, { no_window = true }).lines
                    else
                        lines = {}
                    end
                elseif not run.hidden then
                    local visible_end = self:_run_visible_end_row(run) or summary_row
                    if visible_end >= summary_row + 1 then
                        lines = vim.api.nvim_buf_get_lines(self._buf, summary_row + 1, visible_end + 1, false)
                    else
                        lines = {}
                    end
                else
                    lines = run.expanded_inner_lines or {}
                end
                local text = (table.concat(lines or {}, "\n"):gsub("%s+$", ""))
                return { kind = "run", text = text, start_row = summary_row, end_row = end_row }
            end
        end
    end
    return nil
end

--- What the row resolves to, most specific first: a compaction block, a direct
--- bash block, a tool block, a thinking block, then the message containing it.
---@param row integer 0-indexed
---@return pi.CopyTarget?
function History:copy_target_at(row)
    local target = self:_compaction_target_at(row)
        or self:_bash_target_at(row)
        or self:_tool_target_at(row)
        or self:_thinking_target_at(row)
        or self:_run_target_at(row)
    if target then
        return target
    end
    for _, item in ipairs(self:_resolved_entries()) do
        if row >= item.start_row and row <= item.end_row then
            return {
                kind = item.entry.kind,
                text = item.entry.text or "",
                start_row = item.start_row,
                end_row = item.end_row,
            }
        end
    end
    return nil
end

--- The target for `[count]yy`: one block/message under the cursor, or `count`
--- consecutive messages. A count never widens a block target — a tool block is
--- not a message.
---@param count? integer
---@return pi.CopyTarget?
function History:copy_target_under_cursor(count)
    local win = self:win()
    if not win then
        return nil
    end
    local row = vim.api.nvim_win_get_cursor(win)[1] - 1
    count = math.max(1, count or 1)
    if count == 1 then
        return self:copy_target_at(row)
    end
    local resolved = self:_resolved_entries()
    local first
    for i, item in ipairs(resolved) do
        if row >= item.start_row and row <= item.end_row then
            first = i
            break
        end
    end
    if not first then
        return nil
    end
    local last = math.min(#resolved, first + count - 1)
    local texts = {}
    for i = first, last do
        local text = resolved[i].entry.text
        if text and text ~= "" then
            texts[#texts + 1] = text
        end
    end
    return {
        kind = "messages",
        text = table.concat(texts, "\n\n"),
        start_row = resolved[first].start_row,
        end_row = resolved[last].end_row,
        count = last - first + 1,
    }
end

--- The text `:PiCopy` writes for a 1-indexed line range.
---
--- Source text when the range lines up with message boundaries or is exactly
--- one sub-block; otherwise the buffer's rendered lines, because a partial
--- selection has no source equivalent (a box-drawn table row, a folded tool
--- tail). Reporting the difference is the caller's job.
---@param line1 integer
---@param line2 integer
---@return { text: string, whole: boolean, messages: integer, lines: integer }
function History:copy_range_text(line1, line2)
    local count = vim.api.nvim_buf_line_count(self._buf)
    local first = math.max(0, math.min(line1, line2) - 1)
    local last = math.min(count - 1, math.max(line1, line2) - 1)
    local sub = self:copy_target_at(first)
    if sub and sub.kind ~= "user" and sub.kind ~= "assistant" and sub.start_row == first and sub.end_row == last then
        return { text = sub.text, whole = true, messages = 0, lines = last - first + 1 }
    end
    local covered = {}
    for _, item in ipairs(self:_resolved_entries()) do
        if item.end_row >= first and item.start_row <= last then
            if item.start_row < first or item.end_row > last then
                covered = nil
                break
            end
            covered[#covered + 1] = item
        end
    end
    if covered and #covered > 0 then
        local texts = {}
        for _, item in ipairs(covered) do
            local text = item.entry.text
            if text and text ~= "" then
                texts[#texts + 1] = text
            end
        end
        return { text = table.concat(texts, "\n\n"), whole = true, messages = #covered, lines = last - first + 1 }
    end
    local lines = vim.api.nvim_buf_get_lines(self._buf, first, last + 1, false)
    return { text = table.concat(lines, "\n"), whole = false, messages = 0, lines = #lines }
end

return History
