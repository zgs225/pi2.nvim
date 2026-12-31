--- Sub-agent tool display helpers (labels, manifest names, result parsing).

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")

local M = {}

---@type table<string, boolean>
local SUBAGENT_TOOLS = {
    list_subagents = true,
    read_subagent = true,
    list_batches = true,
    dispatch_subagents = true,
    message_subagent = true,
    poll_subagents = true,
    wait_subagents = true,
    stop_subagents = true,
}

---@type table<string, table<string, string>>
local LABELS = {
    zh = {
        list_subagents = "子·列表",
        read_subagent = "子·读",
        list_batches = "子·批次",
        dispatch_subagents = "子·派发",
        message_subagent = "子·消息",
        poll_subagents = "子·轮询",
        wait_subagents = "子·等待",
        stop_subagents = "子·停止",
    },
    en = {
        list_subagents = "sub·list",
        read_subagent = "sub·read",
        list_batches = "sub·batches",
        dispatch_subagents = "sub·dispatch",
        message_subagent = "sub·msg",
        poll_subagents = "sub·poll",
        wait_subagents = "sub·wait",
        stop_subagents = "sub·stop",
    },
}

---@param tool_name string
---@return boolean
function M.is_subagent_tool(tool_name)
    return SUBAGENT_TOOLS[tool_name] == true
end

---@return string
local function locale_hint()
    local parts = {}
    for _, key in ipairs({ "LANG", "LC_ALL", "LC_MESSAGES" }) do
        local v = vim.fn.getenv(key)
        if v and v ~= vim.NIL then
            local s = tostring(v)
            if s ~= "" then
                parts[#parts + 1] = s
            end
        end
    end
    local ok, helplang = pcall(function()
        return vim.o.helplang
    end)
    if ok and type(helplang) == "string" and helplang ~= "" then
        parts[#parts + 1] = helplang
    end
    return table.concat(parts, " ")
end

--- Auto language: title.lang when set, else `zh` for Chinese UI locales.
---@return "zh"|"en"
function M.resolve_lang()
    local title = Config.options.title or {}
    local lang = title.lang
    if type(lang) == "string" and lang ~= "" then
        if lang:match("^zh") then
            return "zh"
        end
        return "en"
    end
    if locale_hint():match("zh") then
        return "zh"
    end
    return "en"
end

---@param tool_name string
---@return string
function M.display_name(tool_name)
    local lang = M.resolve_lang()
    local table_for_lang = LABELS[lang] or LABELS.en
    return table_for_lang[tool_name] or tool_name
end

---@param id? string
---@return string?
function M.short_id(id)
    if type(id) ~= "string" or id == "" then
        return nil
    end
    local subcfg = Config.options.subagent or {}
    if subcfg.show_full_ids == true then
        return id
    end
    if #id <= 8 then
        return id
    end
    return "…" .. id:sub(-6)
end

--- Manifest display name (same source as :PiSessions child rows).
---
--- Tool rendering has no session context to hand, and the row lives in the
--- parent's workspace manifest (not necessarily Neovim's cwd), so the workspace
--- is a hint: `Manifest.locate` searches the live sessions' workspaces and the
--- manifests on disk when the hint misses.
---@param child_id? string
---@param cwd? string workspace cwd expected to own the row (default: locate it)
---@return string?
function M.child_name(child_id, cwd)
    if type(child_id) ~= "string" or child_id == "" then
        return nil
    end
    local entry = Manifest.locate(child_id, cwd)
    if entry and type(entry.name) == "string" and entry.name ~= "" then
        return entry.name
    end
    return nil
end

--- Worktree glyph, matching the `󰙅 <name>` badge of the chat title and of
--- :PiSessions rows.
local WORKTREE_GLYPH = "󰙅"

--- Badge label of a *create* request (`{ create = true | { name … } }`): the
--- name the item asks for, else `+new` for an anonymous checkout. A request is
--- not an assignment — nothing exists yet while the item runs — so it is drawn
--- only on the request-side fallbacks (a result item's checkout wins).
local CREATE_REQUEST_LABEL = "+new"

--- Display label of a worktree reference as carried by a dispatch/batch item
--- or a manifest row (`{ kind = "linked", path = string, name? = string }`):
--- the checkout's name, else its directory name, else the path itself.
---
--- The request shape of a spawn item is covered too: `{ path }` resolves through
--- the path branch, while `{ create = true | { name … } }` has no checkout yet
--- and is labelled by the requested name, else `+new`.
---@param worktree any
---@return string?
function M.worktree_label(worktree)
    if type(worktree) ~= "table" then
        return nil
    end
    if type(worktree.name) == "string" and worktree.name ~= "" then
        return worktree.name
    end
    local path = type(worktree.path) == "string" and worktree.path or ""
    if path == "" then
        local create = worktree.create
        if create == nil then
            return nil
        end
        if type(create) == "table" and type(create.name) == "string" and create.name ~= "" then
            return create.name
        end
        return CREATE_REQUEST_LABEL
    end
    -- `:t` keeps a trailing separator, so trim it before asking for the tail.
    local trimmed = path:gsub("/+$", "")
    local base = vim.fn.fnamemodify(trimmed ~= "" and trimmed or path, ":t")
    if type(base) == "string" and base ~= "" then
        return base
    end
    return path
end

--- Append the assigned worktree badge to a label: `worker 󰙅 wt-1`. Without a
--- worktree the label is returned untouched, so a non-isolated dispatch renders
--- exactly as before.
---
--- A checkout named exactly like the item (`{ create = { name = "auth-review" } }`
--- on an item named `auth-review`, and the common case where the model reuses one
--- word for both) keeps the glyph and drops the repeated name: the badge is there
--- to say "isolated checkout", and printing the label twice says nothing.
---@param label string
---@param worktree any
---@return string
function M.with_worktree(label, worktree)
    local wt = M.worktree_label(worktree)
    if not wt then
        return label
    end
    if wt == label then
        return label .. " " .. WORKTREE_GLYPH
    end
    return label .. " " .. WORKTREE_GLYPH .. " " .. wt
end

--- A one-line rendering of `text`: newlines and whitespace runs collapsed, ANSI
--- stripped. Declared before the label helpers below because a Lua `local` is
--- not hoisted: one declared after its first use is just nil there.
--- Lazy require: pi.ui.chat.tools requires this module at load time.
---@param text string
---@return string
local function flatten(text)
    return require("pi.ui.chat.tools").flatten_line(text)
end

--- Characters of a reuse item's `message` kept as its fallback label.
local MESSAGE_LABEL_CHARS = 40

--- Characters of an error excerpt on a failed row, and of an inline row's status.
local EXCERPT_CHARS = 80

--- First `EXCERPT_CHARS` **characters** of `text`, flattened, `…` when cut.
---
--- Characters, not bytes: `error:sub(1, 80)` on a Chinese message cuts a UTF-8
--- sequence in half and puts the raw fragment (`<e9><94>`) in the buffer, which
--- is what a failed row used to render.
---@param text string
---@param max? integer characters to keep (default EXCERPT_CHARS)
---@return string
function M.excerpt(text, max)
    max = max or EXCERPT_CHARS
    local flat = flatten(text)
    if vim.fn.strchars(flat) <= max then
        return flat
    end
    return vim.fn.strcharpart(flat, 0, max) .. "…"
end

--- Label of a reuse item the manifest cannot name.
---
--- A `{ target, message }` item carries no name of its own: its label comes from
--- the manifest row of the child it names. That row can be absent — the block is
--- replayed on another machine, or from another workspace — and the id is then
--- all that is left of the child's identity. A truncated UUID says nothing a
--- human can read, and two unnamed rows are indistinguishable from each other,
--- while the follow-up `message` is durable (it lives in the transcript, not in
--- the manifest) and states what the row asked for. It is the fallback that
--- survives a replay.
---@param item? table
---@return string?
function M.reuse_message_label(item)
    local message = type(item) == "table" and item.message or nil
    if type(message) ~= "string" then
        return nil
    end
    local text = vim.trim(flatten(message))
    if text == "" then
        return nil
    end
    if vim.fn.strchars(text) > MESSAGE_LABEL_CHARS then
        text = vim.fn.strcharpart(text, 0, MESSAGE_LABEL_CHARS) .. "…"
    end
    if M.resolve_lang() == "zh" then
        return ("子会话「%s」"):format(text)
    end
    return ('sub-session "%s"'):format(text)
end

--- Item label with the worktree explicitly given. `worktree` is the actual
--- assignment when the caller already knows it (a result item), so a reuse item
--- needs at most one manifest lookup for both its name and its checkout.
--- `false` suppresses the badge entirely (an item that never started, whose
--- request therefore never reached a child).
---
--- `fallback_item` is the same item in its other shape — the tool input when
--- `item` is a result row, or the other way round — consulted only for the
--- `message` a reuse item needs when the manifest cannot name its child: a batch
--- snapshot normally echoes the message back, but an older record need not.
---@param item table
---@param worktree table|false?
---@param fallback_item? table
---@return string
local function label_with_worktree(item, worktree, fallback_item)
    local suppress = worktree == false
    if type(item.task) == "string" and item.task ~= "" then
        local label
        if type(item.name) == "string" and item.name ~= "" then
            label = item.name
        else
            -- Same derivation the manifest stores as name_source = "fallback".
            label = Manifest.fallback_name(item.task) or "?"
        end
        return M.with_worktree(label, suppress and nil or worktree)
    end
    if type(item.target) == "string" and item.target ~= "" then
        -- The row the reuse item names carries the child's current checkout.
        local entry = Manifest.locate(item.target)
        local name = entry and type(entry.name) == "string" and entry.name ~= "" and entry.name or nil
        local assigned = not suppress
                and (worktree or (entry and type(entry.assigned_worktree) == "table" and entry.assigned_worktree))
            or nil
        -- Name (manifest) > message (survives a replay) > truncated id.
        local label = name
            or M.reuse_message_label(item)
            or M.reuse_message_label(fallback_item)
            or M.short_id(item.target)
            or item.target
        return M.with_worktree(label, assigned)
    end
    return "?"
end

--- Item label, badged with the checkout it runs in.
---
--- `worktree` overrides where the badge comes from: a table is the checkout the
--- caller already resolved (a result item's assignment, or the caller's own
--- lookup), `false` drops the badge, and `nil` derives it from the item — its
--- own `worktree` request (a block replayed before any result) or, for a reuse
--- item, the child's manifest row.
---@param item table
---@param worktree? table|false
---@return string
function M.item_label(item, worktree)
    if type(item) ~= "table" then
        return "?"
    end
    if worktree == nil then
        worktree = type(item.worktree) == "table" and item.worktree or nil
    end
    return label_with_worktree(item, worktree)
end

--- Format model and thinking level for a dispatch item, e.g. "claude-3-7-sonnet · think: high".
--- Checks item.model and item.thinking_level (or item.think_level), and falls back
--- to manifest config for target sub-agents when not explicitly supplied.
---@param item table
---@param cwd? string workspace cwd expected to own the target's row (default: locate it)
---@return string?
function M.item_config_label(item, cwd)
    if type(item) ~= "table" then
        return nil
    end

    local model = item.model
    local thinking_level = item.thinking_level or item.think_level

    if (not model or not thinking_level) and type(item.target) == "string" and item.target ~= "" then
        local entry = Manifest.locate(item.target, cwd)
        local cfg = entry and entry.config
        if cfg then
            if not model and cfg.model then
                model = cfg.model
            end
            if not thinking_level and cfg.thinking_level then
                thinking_level = cfg.thinking_level
            end
        end
    end

    local model_id
    if type(model) == "table" then
        if type(model.id) == "string" and model.id ~= "" then
            model_id = model.id
        elseif type(model.name) == "string" and model.name ~= "" then
            model_id = model.name
        end
    elseif type(model) == "string" and model ~= "" then
        model_id = model
    end

    local tl_str
    if type(thinking_level) == "string" and thinking_level ~= "" then
        tl_str = "think: " .. thinking_level
    end

    if model_id and tl_str then
        return model_id .. " · " .. tl_str
    elseif model_id then
        return model_id
    elseif tl_str then
        return tl_str
    end
    return nil
end

--- Header detail of a **block** dispatch: the item count and nothing else.
---
--- The body already names every item and marks its state, so anything more on the
--- header spends ink on what the next lines say: the block used to name its only
--- item (a verbatim duplicate of the row below it) and, for a fan-out, break the
--- count down into `新建×N · 续聊×M` — a distinction the rows make by themselves,
--- and one that competed with the aggregate state the header already carries to
--- the right of the name. A single item never renders a block at all (see
--- M.dispatch_inline), which is why only `N 项` / `N items` remains.
---@param args? table
---@return string?
function M.dispatch_header_detail(args)
    if type(args) ~= "table" or type(args.items) ~= "table" then
        return nil
    end
    local n = #args.items
    if n < 2 then
        return nil
    end
    if M.resolve_lang() == "zh" then
        return ("%d 项"):format(n)
    end
    return ("%d items"):format(n)
end

--- Detail of an **inline** dispatch row: the single item's label (+ its model /
--- thinking level), badged with the checkout it runs in.
---
--- `details` is the parsed tool result once it has landed. A result item's
--- `worktree` is authoritative and replaces the request badge, so an inline row
--- whose item asked for a checkout (`{ create }`, or a borrow the child never
--- got) ends up naming the real one; before the result lands — the row is always
--- written first — the request is what is drawn.
---@param args? table tool input (`items`) of an inline dispatch
---@param details? table parsed tool result details
---@return string?
function M.dispatch_inline_detail(args, details)
    if type(args) ~= "table" or type(args.items) ~= "table" then
        return nil
    end
    local item = args.items[1]
    if type(item) ~= "table" then
        return nil
    end
    local ditem = type(details) == "table" and type(details.items) == "table" and details.items[1] or nil
    local worktree ---@type table|false?
    if type(ditem) == "table" and type(ditem.worktree) == "table" then
        worktree = ditem.worktree
    elseif type(ditem) == "table" then
        -- The result is in and records no checkout: an item that failed or was
        -- cancelled before it got a target never ran in the requested one, so
        -- the request badge would claim a checkout no child was given (same
        -- rule as the block rows). A started item keeps the request label as
        -- the only hint it has.
        local status = ditem.status
        local started = type(ditem.target) == "string" and ditem.target ~= ""
        if not started and (status == "failed" or status == "cancelled") then
            worktree = false
        end
    end
    local label = M.item_label(item, worktree)
    local cfg = M.item_config_label(item)
    if cfg then
        return label .. " (" .. cfg .. ")"
    end
    return label
end

---@class pi.DispatchRow
---@field prefix string  tree prefix incl. indent ("  ├─ " / "  └─ ")
---@field mark string  "" | "·" | "◐" | "✓" | "✗" | "⊘"
---@field mark_hl string|nil  highlight group for the mark (nil when no mark)
---@field label string
---@field excerpt? string  flattened, at most 80 chars

---@class pi.DispatchMark
---@field glyph string
---@field hl string

---@type table<string, pi.DispatchMark>
local DISPATCH_MARKS = {
    queued = { glyph = "·", hl = "Comment" },
    spawning = { glyph = "◐", hl = "PiToolRunning" },
    running = { glyph = "◐", hl = "PiToolRunning" },
    ok = { glyph = "✓", hl = "PiToolStatus" },
    failed = { glyph = "✗", hl = "PiToolError" },
    cancelled = { glyph = "⊘", hl = "PiToolError" },
}

--- Final body rows for a dispatch_subagents block: exactly one row per args
--- item, carrying the tree prefix, the item's state mark, its label and (for
--- failed/cancelled items) a truncated error excerpt. details.items and
--- args.items correspond by index (normalize_item preserves order).
---@param args? table  tool input (block mode always carries `items`)
---@param details? table  parsed tool result details
---@return pi.DispatchRow[]|nil rows  nil when details has no `items` table
function M.dispatch_rows(args, details)
    if type(args) ~= "table" or type(args.items) ~= "table" then
        return nil
    end
    if type(details) ~= "table" or type(details.items) ~= "table" then
        return nil
    end
    local ditems = details.items
    local n = #args.items

    ---@param ditem any
    ---@return string
    local function status_of(ditem)
        if type(ditem) == "table" and type(ditem.status) == "string" then
            return ditem.status
        end
        return "queued"
    end

    -- While every item is still queued no marks are drawn at all: the row
    -- collapses back to the plain on_start tree (zero information, no ink).
    local all_queued = true
    for i = 1, n do
        if status_of(ditems[i]) ~= "queued" then
            all_queued = false
            break
        end
    end

    local rows = {} ---@type pi.DispatchRow[]
    for i = 1, n do
        local aitem = args.items[i]
        local ditem = ditems[i]
        local status = status_of(ditem)
        local mark, mark_hl = "", nil ---@type string, string?
        if not all_queued then
            local spec = DISPATCH_MARKS[status] or DISPATCH_MARKS.queued
            mark, mark_hl = spec.glyph, spec.hl
        end
        -- The result item is authoritative for the assignment (it is what the
        -- batch actually gave the child); the args item is the fallback for a
        -- block replayed before any result detail exists.
        local base_item = (type(ditem) == "table" and ditem) or aitem
        local item_wt = type(base_item) == "table" and type(base_item.worktree) == "table" and base_item.worktree
            or (type(aitem) == "table" and type(aitem.worktree) == "table" and aitem.worktree)
            or nil
        -- An item that failed or was cancelled before it ever got a target never
        -- ran in the checkout that was only *requested* for it: the badge would
        -- claim a checkout no child was given. Started items keep it.
        local started = type(ditem) == "table" and type(ditem.target) == "string" and ditem.target ~= ""
        if item_wt and (status == "failed" or status == "cancelled") and not started then
            item_wt = nil
        end
        -- An item's `ref` is a correlation id the model uses, never something a
        -- human reads: it is deliberately not rendered (it used to be, once the
        -- caller passed one explicitly, which put a second identity token next
        -- to the label — `[explorer] explorer` when the two happened to match).
        local label = label_with_worktree(base_item, item_wt, aitem)
        -- The model / thinking level the item was dispatched with, when one was
        -- stated at all: the running-phase tree shows it, so dropping it when
        -- the mark lands made the same row lose content at the end of the run.
        -- `aitem` is the fallback for a record that does not echo them back.
        local cfg = M.item_config_label(base_item)
        if not cfg and base_item ~= aitem then
            cfg = M.item_config_label(aitem)
        end
        if cfg then
            label = label .. " (" .. cfg .. ")"
        end
        local excerpt ---@type string?
        if
            (status == "failed" or status == "cancelled")
            and type(ditem) == "table"
            and type(ditem.error) == "string"
            and ditem.error ~= ""
        then
            excerpt = M.excerpt(ditem.error)
        end
        rows[i] = {
            prefix = i == n and "  └─ " or "  ├─ ",
            mark = mark,
            mark_hl = mark_hl,
            label = label,
            excerpt = excerpt,
        }
    end
    return rows
end

---@param result? table
---@return table?
function M.result_details(result)
    if type(result) ~= "table" then
        return nil
    end
    if type(result.details) == "table" then
        return result.details
    end
    local content = result.content
    if type(content) == "string" then
        local ok, parsed = pcall(vim.json.decode, content)
        if ok and type(parsed) == "table" then
            return parsed
        end
    elseif type(content) == "table" then
        for _, block in ipairs(content) do
            if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
                local ok, parsed = pcall(vim.json.decode, block.text)
                if ok and type(parsed) == "table" then
                    return parsed
                end
            end
        end
    end
    return nil
end

---@param status string?
---@param lang "zh"|"en"
---@return string
local function status_word(status, lang)
    if status == "completed" or status == "partial" or status == "failed" or status == "cancelled" then
        if lang == "zh" then
            ---@type table<string, string>
            local zh_words = {
                completed = "已完成",
                partial = "部分失败",
                failed = "失败",
                cancelled = "已取消",
            }
            return zh_words[status] or status
        end
        return status
    end
    if lang == "zh" then
        return "进行中"
    end
    return "running"
end

---@param details? table
---@return string?
function M.batch_status_text(details)
    if type(details) ~= "table" then
        return nil
    end
    local summary = details.summary
    local status = details.status
    local lang = M.resolve_lang()
    if type(summary) == "table" and type(summary.total) == "number" and summary.total > 0 then
        local done = summary.done or 0
        local total = summary.total
        return ("%d/%d %s"):format(done, total, status_word(status, lang))
    end
    if type(status) == "string" and status ~= "" then
        return status
    end
    return nil
end

--- Items a batch detail may name before the rest are elided as `+N`.
local BATCH_LABELS_MAX = 3
--- Display width the joined item labels may take.
local BATCH_LABELS_WIDTH = 60

--- Join up to BATCH_LABELS_MAX/BATCH_LABELS_WIDTH of `labels`, eliding the rest
--- as `+N`.
---@param labels string[]
---@return string
local function join_labels(labels)
    local shown = {}
    local width = 0
    for _, label in ipairs(labels) do
        local extra = (#shown > 0 and 2 or 0) + vim.fn.strdisplaywidth(label)
        if #shown >= BATCH_LABELS_MAX or width + extra > BATCH_LABELS_WIDTH then
            shown[#shown + 1] = ("+%d"):format(#labels - #shown)
            break
        end
        shown[#shown + 1] = label
        width = width + extra
    end
    return table.concat(shown, ", ")
end

--- What a `poll_subagents` / `wait_subagents` call is actually about: the
--- labels of the batch's items (`auth-review, schema-fix, +2`).
---
--- `batch …123456` names something the human never typed — the batch id is a
--- handle for the model, and a row of it says nothing about which work is being
--- waited on. The labels come from the persisted batch record (the same source
--- the batch rows in `:PiSessions` use), so a replayed block resolves as well;
--- when the record is gone the id stays as the fallback.
---@param batch_id? string
---@return string?
function M.batch_items_text(batch_id)
    if type(batch_id) ~= "string" or batch_id == "" then
        return nil
    end
    local fallback = "batch " .. (M.short_id(batch_id) or batch_id)
    -- Lazy: batch.lua pulls the session layer, which pulls this module.
    local batch = require("pi.subsessions.batch").get(batch_id)
    local items = batch and batch.items
    if type(items) ~= "table" or #items == 0 then
        return fallback
    end
    local labels, seen = {}, {}
    for _, item in ipairs(items) do
        local label = M.item_label(item)
        if label ~= "?" and not seen[label] then
            seen[label] = true
            labels[#labels + 1] = label
        end
    end
    if #labels == 0 then
        return fallback
    end
    return join_labels(labels)
end

--- Status extra for the inline poll/wait rows: the counters plus the items that
--- did not come back cleanly (`5/5 partial · ✗ schema-fix, ✗ docs-sweep`).
---
--- Those two tools render as a single line with no body, so the header is the
--- only place a failed item can surface — the counters say *how many* failed,
--- never *which* ones.
---@param details? table
---@return string?
function M.batch_outcome_text(details)
    local base = M.batch_status_text(details)
    if not base then
        return nil
    end
    local items = type(details) == "table" and details.items or nil
    if type(items) ~= "table" then
        return base
    end
    local marks = {}
    for _, item in ipairs(items) do
        if item.status == "failed" or item.status == "cancelled" then
            marks[#marks + 1] = DISPATCH_MARKS[item.status].glyph .. " " .. M.item_label(item)
        end
    end
    if #marks == 0 then
        return base
    end
    return base .. " · " .. join_labels(marks)
end

--- Status extra of the **inline** dispatch row: the status word plus, since
--- there is exactly one item, the reason it did not come back cleanly.
---
--- An inline row has no body, so the status word alone (`失败`) would hide the
--- only thing worth reading — the error the block used to append after the row as
--- `— <excerpt>`. A tool-level rejection (a malformed item, an unknown target)
--- arrives as a *normal* result carrying `details.error`, never as `isError`, so
--- it is surfaced here as well: the row is otherwise completely silent about why
--- nothing ran.
---
--- A single item is always `1/1`, so the counter carries no information and is
--- dropped (`completed` / `已完成`, `失败 — <excerpt>`); without a `total = 1`
--- summary the row falls back to `batch_status_text` (with its counter).
---@param details? table
---@return string?
function M.dispatch_inline_status(details)
    if type(details) ~= "table" then
        return nil
    end
    if type(details.error) == "string" and details.error ~= "" then
        return "! " .. M.excerpt(details.error)
    end
    local summary = details.summary
    local base
    if type(summary) == "table" and summary.total == 1 then
        base = status_word(details.status, M.resolve_lang())
    else
        base = M.batch_status_text(details)
    end
    local items = details.items
    if type(items) ~= "table" then
        return base
    end
    for _, item in ipairs(items) do
        if
            type(item) == "table"
            and (item.status == "failed" or item.status == "cancelled")
            and type(item.error) == "string"
            and item.error ~= ""
        then
            local excerpt = M.excerpt(item.error)
            return base and (base .. " — " .. excerpt) or excerpt
        end
    end
    return base
end

---@param details? table
---@return string?
function M.list_subagents_status(details)
    if type(details) ~= "table" or type(details.subagents) ~= "table" then
        return nil
    end
    local total = #details.subagents
    local active = 0
    for _, row in ipairs(details.subagents) do
        if row.status == "active" then
            active = active + 1
        end
    end
    local lang = M.resolve_lang()
    if lang == "zh" then
        return ("(%d 个，%d 活跃)"):format(total, active)
    end
    return ("(%d total, %d active)"):format(total, active)
end

---@param details? table
---@return string?
function M.list_batches_status(details)
    if type(details) ~= "table" or type(details.batches) ~= "table" then
        return nil
    end
    local running = 0
    for _, batch in ipairs(details.batches) do
        if batch.status == "running" or batch.status == "pending" then
            running = running + 1
        end
    end
    local lang = M.resolve_lang()
    if lang == "zh" then
        return ("(%d 个批次，%d 进行中)"):format(#details.batches, running)
    end
    return ("(%d batches, %d running)"):format(#details.batches, running)
end

--- Delivery receipt of a `message_subagent` call.
---
--- `disposition` is pi's own answer and means *accepted*, never delivered, so it
--- is rendered verbatim (`queued` / `handled` / `started`) rather than smoothed
--- into a "sent" that would overstate it. A downgrade — the `steer` had to be
--- re-sent as a queued follow-up — reads `steer→queue`, because the caller asked
--- for a mid-run correction and did not get one.
---@param details? table
---@return string?
function M.message_status(details)
    if type(details) ~= "table" then
        return nil
    end
    if type(details.error) == "string" and details.error ~= "" then
        return "! " .. M.excerpt(details.error, 60)
    end
    local parts = {}
    local mode = details.mode
    if type(mode) == "string" and mode ~= "" then
        parts[#parts + 1] = details.downgraded and (mode .. "→queue") or mode
    end
    local disposition = details.disposition
    if type(disposition) == "string" and disposition ~= "" then
        parts[#parts + 1] = disposition
    end
    if #parts == 0 then
        return nil
    end
    return "(" .. table.concat(parts, " · ") .. ")"
end

--- Status values a worker report may close with. Anything else is not a
--- marker (see M.split_report_status).
---@type table<string, boolean>
local REPORT_STATUSES = {
    ok = true,
    blocked = true,
    failed = true,
}

--- Split a worker's trailing status marker off its report.
---
--- Children are told to close with a single STATUS line
--- (extensions/subagent-child.ts WORKER_NOTE). Only the last non-empty line is
--- inspected, and only a legal value counts: no marker, an unknown word, or a
--- marker with nothing before it all return nil plus the report untouched, so a
--- missing marker never fabricates a status.
---@param report string
---@return "ok"|"blocked"|"failed"|nil status
---@return string body
function M.split_report_status(report)
    if type(report) ~= "string" or report == "" then
        return nil, report
    end

    -- Offsets of the last line that has non-whitespace content.
    local last_text, last_start = nil, nil
    local pos = 1
    while pos <= #report do
        local nl = report:find("\n", pos, true)
        local line_end = nl and (nl - 1) or #report
        local line = report:sub(pos, line_end)
        if line:match("%S") then
            last_text, last_start = line, pos
        end
        if not nl then
            break
        end
        pos = nl + 1
    end

    -- STATUS is matched case-insensitively (the line is lowercased first; only
    -- the marker word is ever needed from it).
    local status = last_text and last_text:lower():match("^%s*status:%s*(%w+)%s*$")
    if not status or not REPORT_STATUSES[status] then
        return nil, report
    end

    local body = report:sub(1, last_start - 1):gsub("%s+$", "")
    if body == "" then
        -- Marker only, no report to attach it to.
        return nil, report
    end
    return status, body
end

--- Completion report injected into the parent chat (user-spawned children).
---
--- The header only changes when the worker actually closed with a status marker
--- (M.split_report_status): a report without one keeps this wording byte for
--- byte, so children that never learned the marker render exactly as before and
--- no status is invented for them.
---@param name string
---@param report string
---@return string
function M.completion_report(name, report)
    local status, body = M.split_report_status(report)
    if M.resolve_lang() == "zh" then
        if status then
            return ("[子会话「%s」已完成：%s] %s"):format(name, status, body)
        end
        return ("[子会话「%s」已完成] %s"):format(name, report)
    end
    if status then
        return ('[Sub-session "%s" completed: %s] %s'):format(name, status, body)
    end
    return ('[Sub-session "%s" completed] %s'):format(name, report)
end

--- Failure notice injected into the parent chat (user-spawned children).
---
--- A failed run has no report to quote, so the notice carries the reason the
--- backend recorded instead. It is deliberately distinct from
--- M.completion_report: "completed: failed" would read as a self-declared
--- outcome, while this line says the child never got to report anything.
---@param name string
---@param reason string Provider/runtime error text, e.g. `429: {"…insufficient_quota"}`
---@return string
function M.failure_report(name, reason)
    local detail = type(reason) == "string" and reason ~= "" and reason or "unknown error"
    if M.resolve_lang() == "zh" then
        return ("[子会话「%s」失败] %s"):format(name, detail)
    end
    return ('[Sub-session "%s" failed] %s'):format(name, detail)
end

--- dispatch renders inline for a **single** item, like `read` or `bash`: one row
--- naming the item (plus the model / thinking level it was given) with a status
--- at the end of the line.
---
--- `wait` no longer decides the shape. It only decides whether the tool call
--- blocks, which the row cannot show anyway: the batch marks that would make a
--- block worth its second line are drawn once, from the snapshot the call
--- returns, so a single-item tree was a row repeating the header detail verbatim
--- above a mark that never changed. A real fan-out keeps the block, where one
--- row per item and its state mark are the whole point.
---@param args? table
---@return boolean
function M.dispatch_inline(args)
    if type(args) ~= "table" or type(args.items) ~= "table" then
        return true
    end
    return #args.items == 1
end

return M
