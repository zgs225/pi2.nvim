--- Pi public API.

---@class Pi
local M = {}

local Config = require("pi.config")

local is_initialized = false

---@param chat pi.Chat
---@param mode? pi.LayoutMode
local function show_chat(chat, mode)
    if mode and chat:layout() ~= mode then
        chat:set_layout(mode)
        chat:focus_prompt()
    else
        chat:ensure_shown_and_focus_prompt()
    end
end

---@param opts? pi.Options
function M.setup(opts)
    Config.setup(opts)
    -- Global entry points (`<leader>ap` etc). Registered on every setup() call so
    -- a live re-setup picks up a changed `keymaps` block; cheap by construction
    -- (no I/O, overwrites the same lhs).
    require("pi.keymaps").register()

    if is_initialized then
        return
    end

    is_initialized = true

    vim.treesitter.language.register("markdown", require("pi.filetypes").history)
    require("pi.ui.highlights").setup()
    require("pi.attention").setup_autocmds()
    require("pi.sessions.manager").setup_autocmds()
    require("pi.terminal_status").setup_autocmds()
    require("pi.commands").setup()
    require("pi.ui.winfix").setup()
    require("pi.paste").setup()
    pcall(function()
        local Subsessions = require("pi.subsessions")
        -- Only the scopes a tab can show now are rebuilt on this path; the disk
        -- backstop (one manifest per workspace ever used) is swept on a timer so
        -- the editor's first frame never waits for it.
        Subsessions.rebuild_visible_statuses()
        Subsessions.schedule_background_rebuild()
    end)
    pcall(function()
        require("pi.prewarm").setup()
    end)
end

--- Number of normal (non-floating) windows in `tab`.
---@param tab pi.TabId
---@return integer
local function frame_window_count(tab)
    local n = 0
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if vim.api.nvim_win_get_config(win).relative == "" then
            n = n + 1
        end
    end
    return n
end

--- The agent owns its tab: with `layout.side.full_tab = "always"` (the
--- default) a tab that already shows more than one window cannot be taken
--- over, so give the new session a fresh tab instead of falling back to the
--- split layout. `"auto"` / `"never"` never open a tab here, and a float
--- layout does not own the tab at all.
---@param opts? pi.SessionCreateOpts
local function ensure_agent_tab(opts)
    if Config.resolve_side_layout().full_tab ~= "always" then
        return
    end
    local mode = (opts and opts.layout) or Config.resolve_default_layout_mode()
    if mode ~= "side" then
        return
    end
    if frame_window_count(vim.api.nvim_get_current_tabpage()) > 1 then
        vim.cmd("tabnew")
    end
end

--- Open a fresh session in a new tabpage. Uses `layout.default` from config.
function M.new_tab()
    require("pi.sessions.manager").new_tab()
end

--- Show the chat and focus the prompt. Creates a session if none exists.
---@param opts? pi.SessionCreateOpts
function M.show(opts)
    local Sessions = require("pi.sessions.manager")
    local existing = Sessions.get()
    if existing then
        show_chat(existing.chat, opts and opts.layout or nil)
        return
    end

    ensure_agent_tab(opts)
    local session = Sessions.get_or_create(opts)
    if session then
        session.chat:ensure_shown_and_focus_prompt()
    end
end

--- Toggle the chat. If a layout is given and the chat is visible in another
--- layout, switch to that layout instead of hiding. Creates a session if none exists.
---@param opts? pi.SessionCreateOpts
function M.toggle(opts)
    local Sessions = require("pi.sessions.manager")
    local existing = Sessions.get()
    if not existing then
        ensure_agent_tab(opts)
        local session = Sessions.get_or_create(opts)
        if session then
            session.chat:ensure_shown_and_focus_prompt()
        end
        return
    end

    local requested_layout = opts and opts.layout or nil
    if existing.chat:ui_visible() then
        if requested_layout and existing.chat:layout() ~= requested_layout then
            existing.chat:set_layout(requested_layout)
            existing.chat:focus_prompt()
        else
            existing.chat:hide_ui()
        end
        return
    end

    -- Restore the panels that were open when the UI was last toggled off.
    if requested_layout and existing.chat:layout() ~= requested_layout then
        existing.chat:set_layout(requested_layout)
    end
    existing.chat:show_ui()
end

--- Continue the most recent session for the current cwd.
---@param opts? pi.SessionCreateOpts
function M.continue_session(opts)
    require("pi.sessions.manager").continue_session(opts)
end

--- Show a picker to resume a past session.
---@param opts? pi.SessionCreateOpts
function M.resume_session(opts)
    require("pi.sessions.manager").resume_session(opts)
end

--- Toggle the whole π UI of the current tab: the chat windows plus the side
--- panels (`:PiSessions`, `:PiTasks`, `:PiTodo`). The panels that were open when
--- it hid are reopened on the next toggle. With no session in the tab the
--- panels are still π UI, so the toggle closes them (a sessions dashboard).
function M.toggle_chat()
    local session = require("pi.sessions.manager").get()
    if not session then
        local tab = vim.api.nvim_get_current_tabpage()
        local Sessions = require("pi.ui.sessions")
        local Tasks = require("pi.ui.tasks")
        local Todo = require("pi.todo")
        if not (Sessions.win(tab) or Tasks.win(tab) or Todo.win(tab)) then
            return
        end
        Sessions.close_tab(tab)
        Tasks.close_tab(tab)
        Todo.close_tab(tab)
        return
    end
    session.chat:toggle()
end

--- Toggle between side and float layout. No-op if no session exists.
--- If given, callback runs after pi has switched layouts, focused the new
--- prompt window, and requested insert mode.
---@param cb? fun(layout: pi.LayoutMode)
function M.toggle_layout(cb)
    local session = require("pi.sessions.manager").get()
    if not session then
        return
    end
    if cb then
        session.chat:toggle_layout(function()
            cb(session.chat:layout())
        end)
    else
        session.chat:toggle_layout()
    end
end

--- Check whether the chat is currently visible.
---@return boolean
function M.is_visible()
    local session = require("pi.sessions.manager").get()
    return session ~= nil and session.chat:is_visible()
end

--- Return the current chat layout mode.
--- Returns nil if no session is active.
---@return pi.LayoutMode?
function M.layout()
    local session = require("pi.sessions.manager").get()
    if not session then
        return nil
    end
    return session.chat:layout()
end

--- Abort the current agent operation.
--- In a child view only that sub-session is interrupted (its own pending batch
--- items settle as cancelled so a parent blocked in `wait_subagents` wakes up);
--- the parent session and its other sub-sessions are left alone. In a parent
--- view the parent and its own sub-sessions are interrupted. Running
--- sub-sessions keep their RPC process (abort is not stop); a sub-session that
--- is still spawning is reclaimed instead, since it never received a task.
function M.abort()
    local Sessions = require("pi.sessions.manager")
    local session = Sessions.get()
    if not session then
        return
    end

    local Manifest = require("pi.subsessions.manifest")
    local Batch = require("pi.subsessions.batch")
    local Subsessions = require("pi.subsessions")
    local Attention = require("pi.attention")

    -- Every manifest / batch row here belongs to the session's workspace, which
    -- is the parent's cwd (a child carries it in `manifest_cwd`) and not
    -- necessarily Neovim's cwd.
    local workspace = Manifest.workspace(session)

    --- Manifest row of a session, read from the workspace that owns it, falling
    --- back to locating the row across workspaces.
    ---@param target pi.Session?
    ---@return table? entry
    ---@return string? cwd workspace that owns the row
    local function manifest_entry_of(target)
        if not target or type(target.id) ~= "string" then
            return nil, nil
        end
        local cwd = Manifest.workspace(target)
        local entry = Manifest.load(cwd)[target.id]
        if type(entry) == "table" then
            return entry, cwd
        end
        local located, located_cwd = Manifest.locate(target.id, cwd)
        return located, located_cwd or cwd
    end

    ---@param target pi.Session?
    local function send_abort(target)
        if not target then
            return
        end
        -- Record which run is being aborted before sending it: an `agent_settled`
        -- carries no generation of its own, and the parent may reuse this child
        -- before the settle arrives — the watermark is what tells the two runs
        -- apart (see Subsessions.mark_child_aborted).
        if target.id then
            local entry = manifest_entry_of(target)
            if type(entry) == "table" and type(entry.run_generation) == "number" then
                pcall(function()
                    Subsessions.mark_child_aborted(target.id, entry.run_generation)
                end)
            end
        end
        if target.rpc and target.rpc:is_running() then
            -- An abort that lands on a running compaction cancels it: record it
            -- on that compaction's request, so its `success:false` answer is not
            -- reported as a failure (see `pi.compact`).
            if target.chat and target.chat:is_compacting() and target._compaction_request then
                target._compaction_request.cancelled = true
            end
            target.rpc:send({ type = "abort" })
        end
        pcall(function()
            Attention.clear_session(target)
        end)
    end

    -- The manifest parent of a session, ignoring a self-referential entry (the
    -- test fixtures write one) and ignoring `session.parent_id`, which survives
    -- on a process object reused by :PiResume.
    ---@param target pi.Session?
    ---@return string?
    local function manifest_parent_of(target)
        if not target or not target.id then
            return nil
        end
        local entry = manifest_entry_of(target)
        if
            type(entry) == "table"
            and type(entry.parent_id) == "string"
            and entry.parent_id ~= ""
            and entry.parent_id ~= target.id
        then
            return entry.parent_id
        end
        return nil
    end

    local is_child = (type(session.view_parent_id) == "string" and session.view_parent_id ~= "")
        or manifest_parent_of(session) ~= nil

    -- Interrupt every active child of `lineage` (abort only, processes stay alive).
    ---@param lineage string
    ---@param cwd? string workspace that owns the lineage's child rows
    local function interrupt_children(lineage, cwd)
        if type(lineage) ~= "string" or lineage == "" then
            return
        end
        local ok, children = pcall(Manifest.children_of, lineage, cwd)
        if not ok or type(children) ~= "table" then
            return
        end
        local seen = {}
        for _, entry in ipairs(children) do
            local cid = entry._id
            if cid and cid ~= session.id and not seen[cid] then
                seen[cid] = true
                if entry.status == "active" then
                    pcall(function()
                        send_abort(Sessions.get_by_id(cid))
                    end)
                end
            end
        end
    end

    if is_child then
        send_abort(session)

        -- This child's own rows live in its parent's workspace.
        local entry, cwd = manifest_entry_of(session)
        cwd = cwd or workspace

        -- Stop in-flight interactive spawns owned by this child (a grandchild
        -- that has not received its task yet). This is the child's own lineage,
        -- never the parent's.
        pcall(function()
            Subsessions.mark_lineage_aborted(Manifest.lineage_for_session(session, cwd))
        end)

        local generation
        if type(entry) == "table" and type(entry.run_generation) == "number" then
            generation = entry.run_generation
        end
        pcall(function()
            Batch.interrupt_items_for_child(session.id, {
                generation = generation,
                reason = "cancelled: user aborted",
                cwd = cwd,
            })
        end)

        -- A child can own children of its own (:PiSubNew from its view).
        interrupt_children(Manifest.lineage_for_session(session, cwd), cwd)
        return
    end

    local lineage = Manifest.lineage_for_session(session, workspace)
    local parent_key = (lineage ~= "" and lineage) or session.id

    send_abort(session)

    if parent_key then
        pcall(function()
            Subsessions.mark_lineage_aborted(parent_key)
        end)
        pcall(function()
            Batch.abort_for_parent(parent_key, workspace)
        end)
        interrupt_children(parent_key, workspace)
    end
end

--- Abort a running direct bash command (! prefix).
function M.abort_bash()
    local session = require("pi.sessions.manager").get()
    if session and session.rpc:is_running() then
        session.rpc:send({ type = "abort_bash" })
    end
end

--- Cancel an in-progress auto-retry backoff (the "Retrying…" state). Only
--- takes effect while the core is between retry attempts; the retry is
--- cancelled and the failed turn ends. Sent by the double-<Esc> abort gesture
--- during the retry window.
function M.abort_retry()
    local session = require("pi.sessions.manager").get()
    if session and session.rpc:is_running() then
        session.rpc:send({ type = "abort_retry" })
    end
end

---@param command "set_steering_mode"|"set_follow_up_mode"
---@param label string human-readable mode name for notifications ("Steering mode")
---@param mode "all"|"one-at-a-time"
local function set_queue_mode(command, label, mode)
    local Notify = require("pi.notify")
    if mode ~= "all" and mode ~= "one-at-a-time" then
        Notify.error(label .. ' must be "all" or "one-at-a-time"')
        return
    end

    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        Notify.warn("No active session")
        return
    end

    local cmd = { type = command, mode = mode }
    local sent = session.rpc:send(cmd, function(res)
        vim.schedule(function()
            if res.success then
                Notify.info(label .. ": " .. mode)
            else
                Notify.error("Failed to set " .. label:lower() .. ": " .. (res.error or "unknown error"))
            end
        end)
    end)
    if not sent then
        Notify.error("Failed to send " .. label:lower() .. " command")
    end
end

--- Set how the backend delivers queued steering messages (the `steer` RPC and
--- `streamingBehavior = "steer"`). `"all"` delivers every queued steer after
--- the current assistant turn finishes its tool calls; `"one-at-a-time"` (the
--- backend default) delivers one steer per turn boundary. This is per-session
--- backend state, so — like the other session settings (thinking level, model,
--- auto-compaction) — it applies to the current tab's session and does not
--- cascade to sub-sessions.
---@param mode "all"|"one-at-a-time"
function M.set_steering_mode(mode)
    set_queue_mode("set_steering_mode", "Steering mode", mode)
end

--- Set how the backend delivers queued follow-up messages (the `follow_up`
--- RPC). `"all"` delivers every queued follow-up once the agent finishes;
--- `"one-at-a-time"` (the backend default) delivers one per completion. This
--- is per-session backend state, so it applies to the current tab's session and
--- does not cascade to sub-sessions.
---@param mode "all"|"one-at-a-time"
function M.set_follow_up_mode(mode)
    set_queue_mode("set_follow_up_mode", "Follow-up mode", mode)
end

--- Stop the process and close the chat.
function M.stop()
    require("pi.sessions.manager").stop()
end

--- Open the next queued π attention request.
---@return boolean opened
function M.attention()
    return require("pi.attention").open_next()
end

--- Count active attention requests for a tab.
--- Pass nil or 0 for the current tab.
---@param tab? pi.TabId|0
---@return integer
function M.attention_count(tab)
    return require("pi.attention").count(tab)
end

--- Count active attention requests across all tabs.
---@return integer
function M.attention_total()
    return require("pi.attention").total_count()
end

--- Return a snapshot of the current attention state.
---@param current_tab? pi.TabId|0
---@return pi.AttentionState
function M.attention_state(current_tab)
    return require("pi.attention").state(current_tab)
end

---@param tab? pi.TabId|0
---@return boolean
function M.has_attention(tab)
    return require("pi.attention").has_attention(tab)
end

--- Start a new conversation in the current session.
function M.new_session()
    require("pi.sessions.manager").new_session()
end

--- Navigate the session tree (:PiTree): pick a past conversation point and
--- move the session leaf to it, optionally summarizing the abandoned branch.
function M.tree()
    require("pi.tree").open()
end

--- Fork the current session (:PiFork): pick a past user message and start a
--- new session from it — the new session replays history up to that message,
--- and the message text lands back in the prompt for editing and resending.
--- Refused while the agent is streaming; cancellable by extensions.
function M.fork()
    require("pi.fork").fork()
end

--- Clone the current session (:PiClone): duplicate the current active branch
--- into a new session file at the current position. The chat keeps its
--- content; only the backing file and the sessions overview change. Refused
--- while the agent is streaming; cancellable by extensions.
function M.clone()
    require("pi.fork").clone()
end

--- Start a fresh conversation in a new git worktree (`pi.worktree_new`): the
--- worktree is created under the repository's worktree root
--- (`Worktree.worktrees_root`, `<repo>/.worktrees/<name>` today) on a detached
--- HEAD and a new tab runs its pi process with that directory as cwd. The
--- checkout is excluded through git's `info/exclude` (the tracked `.gitignore`
--- is never touched), and the current tab's session is left untouched. Refused
--- when the current session already runs in a worktree (no nesting).
---@param opts? pi.WorktreeOpts
function M.worktree_new(opts)
    require("pi.worktree_session").new(opts)
end

--- Fork the current conversation into a new git worktree (`pi.worktree_fork`):
--- a new tab runs a fresh pi process in the worktree, bootstrapped from this
--- session's active branch via `--fork <session file>`. The parent session and
--- its file are left untouched. Refused while streaming, for an empty
--- conversation, and when the current session already runs in a worktree.
---@param opts? pi.WorktreeOpts
function M.worktree_fork(opts)
    require("pi.worktree_session").fork(opts)
end

--- Open a fresh session in an **existing** directory
--- (`:Pi worktree=<name>` / `:PiNewTab worktree=<name>`, `:PiSessions` → `n` / `N`):
--- nothing is ever removed, so a failure leaves the user's work alone. `name`
--- resolves under the repository's worktree root (`Worktree.worktrees_root`; to
--- `<repo>/.worktrees/<name>` today) — a managed linked checkout, or an
--- error naming how to create one (the `:Pi*` commands pass `create = true`,
--- which creates the checkout first; the Lua default is an existing checkout
--- only). `cwd` wins over `name` and may be any existing directory: a linked
--- worktree is attached as worktree metadata (e.g. chat badge, `pi.worktree_*`
--- targets), while the main checkout or a plain project dir starts an ordinary
--- session there. `repo_cwd` scopes `name` resolution and creation to an
--- explicit repository instead of the current tab's repository. The current
--- tabpage is used when `new_tab = false` (refused
--- while it already runs a session, before anything is created), a new tab
--- otherwise (default). A checkout created by this call is released again when
--- the session fails to start. Starting a session is silent; failures notify.
---@param opts pi.WorktreeOpenOpts
---@param callback? fun(session: pi.Session?, err?: string)
function M.worktree_open(opts, callback)
    require("pi.worktree_session").open_existing(opts, callback)
end

--- Move the current worktree session onto an explicit branch
--- (`pi.worktree_branch`), since worktrees start on a detached HEAD.
---@param branch string
function M.worktree_branch(branch)
    require("pi.worktree_session").branch(branch)
end

--- Review a worktree's patch in the diff-review panel and apply it to the
--- main checkout's working tree on explicit accept (`pi.worktree_apply`).
--- Never commits, never touches the index, and never applies automatically.
--- The patch includes untracked files, relative to the worktree's base
--- commit. Refused when the diff is empty; a conflicting apply leaves both
--- checkouts untouched.
---@param opts? pi.WorktreeTargetOpts Target `name` (default: this session's worktree).
function M.worktree_apply(opts)
    require("pi.worktree_session").apply(opts)
end

--- Prefill the worktree session's chat prompt with ship instructions
--- (`pi.worktree_ship`): absolute worktree path, detached HEAD/base commit, and
--- commit/push/PR/conflict requirements. The prompt is not sent and nothing
--- is committed on the user's behalf. Switches to the target session's tab
--- when it is a different (attached) session, otherwise reports why it cannot.
---@param opts? pi.WorktreeTargetOpts Target `name` (default: this session's worktree).
function M.worktree_ship(opts)
    require("pi.worktree_session").ship(opts)
end

--- Remove a worktree after an explicit confirmation (`pi.worktree_remove`):
--- refuses while a session process still runs in it, warns about dirty/ahead
--- work, snapshots the patch first (when `worktree.snapshot_before_remove` is
--- enabled) and refuses to delete when the snapshot fails.
---@param opts? pi.WorktreeTargetOpts Target `name` (default: this session's worktree).
function M.worktree_remove(opts)
    require("pi.worktree_session").remove(opts)
end

--- Run the worktree retention sweep now (`pi.worktree_gc`): the same prune that
--- runs automatically after a create, exposed for manual and scripted use.
--- Only checkouts carrying pi2 metadata are ever pruned — a hand-made
--- `git worktree add` is never touched — and a dirty or ahead checkout is kept.
--- API only: no command, no keymap.
---@param opts? pi.WorktreeRetentionOpts
---@param callback? fun(report: pi.WorktreeRetentionReport?, err: string?)
function M.worktree_gc(opts, callback)
    opts = opts or {}
    local loaded, Retention = pcall(require, "pi.worktree_retention")
    if not loaded or type(Retention) ~= "table" or type(Retention.run) ~= "function" then
        if callback then
            callback(nil, "worktree_gc: pi.worktree_retention unavailable")
        end
        return
    end
    Retention.run(opts, callback)
end

--- Release `git worktree lock`s this plugin set whose owning processes are gone
--- (`pi.worktree_sweep_locks`). A lock set by someone else, recorded on another
--- host, or bearing no pid at all is never released. API only: no command, no
--- keymap.
---@param opts? { cwd?: string } Repository scope (default: process cwd).
---@param callback? fun(report: pi.WorktreeSweepReport?, err: string?)
function M.worktree_sweep_locks(opts, callback)
    opts = opts or {}
    local loaded, Worktree = pcall(require, "pi.worktree")
    if not loaded or type(Worktree) ~= "table" or type(Worktree.sweep_locks) ~= "function" then
        if callback then
            callback(nil, "worktree_sweep_locks: pi.worktree unavailable")
        end
        return
    end
    Worktree.sweep_locks(opts.cwd, callback)
end

--- Toggle the sessions overview list (:PiSessions): a live list of all
--- active sessions with their display name and status (busy/idle/attention).
--- One shared buffer; each tab opens its own window on it.
function M.sessions()
    require("pi.ui.sessions").toggle()
end

--- Toggle the background tasks panel (:PiTasks): a live list of the
--- background bash tasks reported by the bg-tasks extension, with status
--- (running/done/failed/stopped) and durations. One panel per tab.
function M.tasks()
    require("pi.ui.tasks").toggle()
end

--- Start a timed loop in the current tab's session (`/loop`, `:PiLoop start`).
--- `opts.prompt` is optional: when omitted the loop resolves the default
--- prompt from project `<cwd>/.pi/loop.md` > user `<agent_dir>/loop.md` >
--- builtin at start and again before every round; an explicit prompt is
--- literal. Snapshots record `prompt_source` plus optional `prompt_path` and
--- `prompt_truncated`.
--- Optional `cron` (5-field expression) or `at` (strict HH:MM) schedules on wall
--- clock instead of an interval and cannot be combined with `interval` /
--- `interval_ms`; `tz` selects an IANA zone (or nil/"local") and requires
--- `cron`/`at`. `duration` is an alias for `expires_in_ms` (loop TTL), not an
--- interval. `context` is `"reuse"` (session conversation) or `"fresh"` (a clean
--- per-round `loop_round` child session with no parent history) and overrides
--- `loop.context` when given.
---@param opts { prompt?: string, interval?: string|number, interval_ms?: integer, cron?: string, at?: string, tz?: string, max_iterations?: integer, duration?: string|number, expires_in_ms?: integer, until_marker?: string, pace?: "auto"|"fixed", context?: "reuse"|"fresh" }
---@return string|nil id loop id when started
---@return string|nil err error when there is no session or the opts are invalid
function M.loop_start(opts)
    local session = require("pi.sessions.manager").get()
    if not session then
        return nil, "No active session"
    end
    local loop, err = require("pi.loop").start(session, opts)
    if not loop then
        return nil, err
    end
    return loop.id
end

--- List the active timed loops in the current tab's session (`pi.Loop[]`).
---@return pi.Loop[]
function M.loop_list()
    local session = require("pi.sessions.manager").get()
    if not session then
        return {}
    end
    return require("pi.loop").list(session) or {}
end

--- Show one loop by id (or unique id prefix), or all loops when `id` is nil.
---@param id? string
---@return pi.Loop|pi.Loop[]|nil result
---@return string|nil err
function M.loop_status(id)
    local session = require("pi.sessions.manager").get()
    if not session then
        return nil, "No active session"
    end
    return require("pi.loop").status(session, id)
end

---@param action "pause"|"resume"|"run_now"|"stop"
---@param id? string
---@return boolean|nil ok
---@return string|nil err
local function loop_action(action, id)
    local session = require("pi.sessions.manager").get()
    if not session then
        return nil, "No active session"
    end
    local loop, err = require("pi.loop")[action](session, id)
    if not loop then
        return nil, err
    end
    return true
end

--- Pause a loop (or the only loop when `id` is omitted).
---@param id? string
---@return boolean|nil ok
---@return string|nil err
function M.loop_pause(id)
    return loop_action("pause", id)
end

--- Resume a paused loop (or the only loop when `id` is omitted).
---@param id? string
---@return boolean|nil ok
---@return string|nil err
function M.loop_resume(id)
    return loop_action("resume", id)
end

--- Run a loop once immediately without changing its schedule.
---@param id? string
---@return boolean|nil ok
---@return string|nil err
function M.loop_run(id)
    return loop_action("run_now", id)
end

--- Stop and remove a loop (the current running round is not aborted).
---@param id? string
---@return boolean|nil ok
---@return string|nil err
function M.loop_stop(id)
    return loop_action("stop", id)
end

--- List recorded rounds for the current session's loops (optionally one
--- loop), newest first. Backed by the persistent loop history journal.
---@param loop_id? string
---@return pi.LoopHistoryRound[]
function M.loop_rounds(loop_id)
    local session = require("pi.sessions.manager").get()
    if not session then
        return {}
    end
    return require("pi.loop").rounds(session, loop_id) or {}
end

--- Folded persistent history for the current session's loops: loop metadata,
--- rounds and lifecycle events (including closed loops).
---@param loop_id? string
---@return table|nil snapshot
---@return string|nil err
function M.loop_history(loop_id)
    local session = require("pi.sessions.manager").get()
    if not session then
        return nil, "No active session"
    end
    local snapshot = require("pi.loop").history(session)
    if type(loop_id) == "string" and loop_id ~= "" then
        return {
            loops = { [loop_id] = snapshot.loops[loop_id] },
            rounds = { [loop_id] = snapshot.rounds[loop_id] or {} },
            events = { [loop_id] = snapshot.events[loop_id] or {} },
        }
    end
    return snapshot
end

--- Toggle the Loops panel (`:PiLoop` with no arguments).
function M.loops()
    require("pi.ui.loops").toggle()
end

--- Start a session goal in the current tab's session (`/goal`, `:PiGoal`).
--- `opts` may be a plain objective string or a table with `objective` plus
--- optional `done_when`, `turns` (0 = no budget) and `verify`.
---@param opts string|{ objective: string, done_when?: string, turns?: integer, verify?: string }
---@return boolean
function M.goal_start(opts)
    local session = require("pi.sessions.manager").get()
    if not session then
        return false
    end
    if type(opts) == "string" then
        opts = { objective = opts }
    end
    local ok, result = pcall(require("pi.goal").start, opts)
    if not ok then
        return false
    end
    return result ~= nil and result ~= false
end

--- Return the current session's goal table, or nil when there is none.
---@return table|nil
function M.goal_status()
    local session = require("pi.sessions.manager").get()
    if not session then
        return nil
    end
    local ok, result = pcall(require("pi.goal").status)
    if not ok then
        return nil
    end
    return result
end

--- Forward a goal action to the goal module, nil-guarded by the current session.
---@param action "pause"|"resume"|"clear"|"edit"
---@return boolean
local function goal_action(action)
    local session = require("pi.sessions.manager").get()
    if not session then
        return false
    end
    local ok, result = pcall(require("pi.goal")[action])
    if not ok then
        return false
    end
    return result ~= nil and result ~= false
end

--- Pause the current session's active goal.
---@return boolean
function M.goal_pause()
    return goal_action("pause")
end

--- Resume a paused goal.
---@return boolean
function M.goal_resume()
    return goal_action("resume")
end

--- Clear the current session's goal.
---@return boolean
function M.goal_clear()
    return goal_action("clear")
end

--- Open the goal edit form for the current session.
---@return boolean
function M.goal_edit()
    return goal_action("edit")
end

--- Toggle the Goal panel (`:PiGoal` with no arguments).
function M.goals()
    require("pi.ui.goal").toggle()
end

--- Review every file changed by a session (:PiDiff): a floating
--- window with the combined `git diff` of the session's changed files.
--- Untracked files render as full-file additions; <CR>/o jumps to the file
--- and line under the cursor, q closes.
---@param session? pi.Session session whose changed files to review (default: the current tab's)
function M.diff_review(session)
    require("pi.ui.diff_review").open(session)
end

--- Toggle thinking block visibility.
function M.toggle_thinking()
    local session = require("pi.sessions.manager").get()
    if session then
        require("pi.thinking").toggle(session)
    end
end

--- Toggle the startup block between compact and expanded.
function M.toggle_startup_details()
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:toggle_startup_block(false)
    end
end

--- Toggle all expandable history blocks.
---@return boolean changed
function M.toggle_history_blocks()
    local session = require("pi.sessions.manager").get()
    if not session then
        return false
    end
    return session.chat:toggle_history_blocks()
end

--- Cycle to the next thinking level.
function M.cycle_thinking_level()
    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        require("pi.notify").warn("No active session")
        return
    end
    require("pi.thinking").cycle(session)
end

--- Select a thinking level from a picker.
function M.select_thinking_level()
    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        require("pi.notify").warn("No active session")
        return
    end
    require("pi.thinking").select(session)
end

--- Cycle to the next model.
--- If `models` is configured, cycles within the resolved subset.
function M.cycle_model()
    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        require("pi.notify").warn("No active session")
        return
    end
    require("pi.models").cycle(session)
end

--- Select a model from configured models (or all if none configured).
--- Uses Dialog.select for the curated list.
function M.select_model()
    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        require("pi.notify").warn("No active session")
        return
    end
    require("pi.models").select(session)
end

--- Select a model from all available models using vim.ui.select (searchable).
function M.select_model_all()
    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        require("pi.notify").warn("No active session")
        return
    end
    require("pi.models").select_all(session)
end

--- Send an @-mention to the prompt.
--- With no args or command args: mentions current buffer (with visual selection if any).
--- With a loc table: mentions the given path and optional line range.
---@param args? table|{ path: string, start_line?: integer, end_line?: integer }
---@param opts? { focus?: boolean } default: focus = true
function M.send_mention(args, opts)
    local Mentions = require("pi.ui.chat.mentions")
    if args and args.path then
        Mentions.send(args, opts)
    else
        Mentions.send_current(args, opts)
    end
end

--- Attach an image file to the prompt.
---@param path string
---@return boolean
function M.attach_image(path)
    local session = require("pi.sessions.manager").get()
    if session then
        return session.chat:attach_image(path)
    end
    return false
end

--- Paste an image from clipboard as an attachment.
---@return boolean
function M.paste_image()
    local session = require("pi.sessions.manager").get()
    if session then
        local in_prompt = vim.bo.filetype == require("pi.filetypes").prompt
        local cursor = in_prompt and vim.api.nvim_win_get_cursor(0) or nil
        local ok = session.chat:attach_from_clipboard()
        if ok and cursor then
            vim.schedule(function()
                pcall(vim.api.nvim_win_set_cursor, 0, cursor)
                vim.cmd("startinsert")
            end)
        end
        return ok
    end
    return false
end

--- Manually compact conversation context.
---@param custom_instructions? string optional instructions to guide compaction
---@param session? pi.Session session to compact (default: the current tab's)
function M.compact(custom_instructions, session)
    local Notify = require("pi.notify")
    local Sessions = require("pi.sessions.manager")
    if session == nil then
        session = Sessions.get()
        if not session or not session.rpc:is_running() then
            Notify.warn("No active session")
            return
        end
    elseif not session.rpc:is_running() then
        return -- explicit target: silent no-op (the caller owns the warning)
    end
    if session.chat:is_streaming() then
        Notify.warn("Cannot compact while streaming")
        return
    end
    if session.chat:is_compacting() then
        Notify.warn("Compaction is already running")
        return
    end

    -- Remember the focus for the record this compaction will produce: the
    -- session carries it into `compaction_end`, and the focus dialog offers it
    -- again next time. Blank input clears it.
    Sessions.set_compaction_focus(session, custom_instructions)
    -- This request owns its outcome: an abort belongs to the request it was
    -- sent for, so a stale one can never silence a later genuine failure.
    local request = { cancelled = false }
    session._compaction_request = request

    session.chat:set_compacting(true)
    session.chat:set_status({ type = "compaction" })

    ---@type table
    local cmd = { type = "compact" }
    if custom_instructions and custom_instructions ~= "" then
        cmd.customInstructions = custom_instructions
    end

    local sent = session.rpc:send(cmd, function(res)
        vim.schedule(function()
            if session._compaction_request == request then
                session._compaction_request = nil
            end
            if res.success then
                return
            end
            -- An aborted `compact` answers success:false / "Compaction
            -- cancelled" (verified against a real `pi --mode rpc` with the
            -- summarisation call in flight): a cancellation, not a failure.
            -- The outcome is already reported by the `compaction_end` handler
            -- (its notice, the record's `aborted` flag), so turning it into an
            -- ERROR notification would tell the user their own <Esc> was a bug.
            session.chat:set_compacting(false)
            session.chat:set_status(nil)
            if request.cancelled then
                return
            end
            Notify.error("Compaction failed: " .. (res.error or "unknown error"))
        end)
    end)
    if not sent then
        if session._compaction_request == request then
            session._compaction_request = nil
        end
        session.chat:set_compacting(false)
        session.chat:set_status(nil)
    end
end

--- Abort the compaction that is running.
---
--- Sent as the generic `abort` request: pi cancels the summarisation in flight
--- and reports the compaction as aborted, which the history notice renders and
--- `pi.compact_retry` can replay. The abort is recorded on the compaction
--- request it cancels, so the `success:false` answer that comes back is
--- recognized as a cancellation rather than a failure (see `pi.compact`).
---@return boolean aborted True when the abort request was handed to the process
function M.compact_abort()
    local Notify = require("pi.notify")
    local session = require("pi.sessions.manager").get()
    if not session or not session.chat:is_compacting() then
        Notify.warn("No compaction is running")
        return false
    end
    if not session.rpc:is_running() then
        Notify.warn("No active session")
        return false
    end
    if not session.rpc:send({ type = "abort" }) then
        Notify.warn("Could not reach the π process")
        return false
    end
    -- Only after the abort was accepted: a failed send must leave the request
    -- reporting its own real outcome.
    if session._compaction_request then
        session._compaction_request.cancelled = true
    end
    Notify.info("Compaction abort requested")
    return true
end

--- Retry the last compaction when it failed or was aborted, with the same
--- focus text.
---
--- "Same focus" is the session's most recent focus: the failed attempt recorded
--- it, so a retry repeats exactly what the user asked for instead of dropping
--- back to a generic summary. A retry is refused while another compaction runs,
--- and when the last record succeeded (there is nothing to repair then).
---@return boolean retried True when a replacement compaction was started
function M.compact_retry()
    local Notify = require("pi.notify")
    local Sessions = require("pi.sessions.manager")
    local session = Sessions.get()
    if not session then
        Notify.warn("No active session")
        return false
    end
    if session.chat:is_compacting() then
        Notify.warn("A compaction is already running")
        return false
    end

    local state = Sessions.get_compaction_state(session)
    local last = state and state.records[#state.records] or nil
    if not last or not (last.aborted or last.error) then
        Notify.warn("Nothing to retry: the last compaction did not fail")
        return false
    end

    M.compact(state and state.last_focus or nil)
    return true
end

--- Toggle automatic context compaction (backend-global, not session-level).
--- Reads the backend's current setting via get_state, then sends
--- set_auto_compaction with the inverted value. On success the statusline is
--- refreshed so its `compaction` component (`(auto)`) reflects the new state.
--- The backend's setCompactionEnabled writes the global agent settings
--- (`<agent_dir>/settings.json` → `compaction.enabled`), so the toggle
--- persists across pi processes and is not stored in the session file; it
--- carries no new config option here. A project `.pi/settings.json` whose
--- `compaction.enabled` is set wins over that global value on the next read,
--- and already-running sessions do not hot-reload it. Silent no-op when there
--- is no active session.
function M.toggle_auto_compaction()
    local Sessions = require("pi.sessions.manager")
    local session = Sessions.get()
    if not session or not session.rpc:is_running() then
        return
    end
    session.rpc:send({ type = "get_state" }, function(res)
        if not res.success or not res.data or res.data.autoCompactionEnabled == nil then
            return
        end
        local enabled = not res.data.autoCompactionEnabled
        session.rpc:send({ type = "set_auto_compaction", enabled = enabled }, function(res2)
            if not res2.success then
                vim.schedule(function()
                    require("pi.notify").error("Toggle auto compaction failed: " .. (res2.error or "unknown error"))
                end)
                return
            end
            vim.schedule(function()
                Sessions.refresh_state(session)
            end)
        end)
    end)
end

--- Set or show the session display name.
--- With no argument, shows the current name. With a name, sets it.
---@param name? string session name to set (nil to show current)
function M.set_session_name(name)
    local Notify = require("pi.notify")
    local Dialog = require("pi.ui.dialog")
    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        Notify.warn("No active session")
        return
    end

    if name and name ~= "" then
        session.rpc:send({ type = "set_session_name", name = name }, function(res)
            vim.schedule(function()
                if res.success then
                    Notify.info("Session name set: " .. name)
                else
                    Notify.error("Failed to set session name: " .. (res.error or "unknown error"))
                end
            end)
        end)
        return
    end

    -- No name provided — prompt for one, pre-filling with current name
    session.rpc:send({ type = "get_state" }, function(res)
        vim.schedule(function()
            if not res.success then
                Notify.error("Failed to get session state")
                return
            end
            Dialog.input({
                title = "Session Name",
                default = res.data and res.data.sessionName or "",
            }, function(value)
                if value and value ~= "" then
                    M.set_session_name(value)
                end
            end)
        end)
    end)
end

--- Toggle RPC debug logging.
function M.toggle_debug()
    require("pi.rpc").toggle_debug()
end

--- Show a session's stats dashboard (:PiSessionStats, `s` in the sessions
--- overview): identity (display title from get_state's sessionName, falling
--- back to the first user message and "(unnamed)"), message counts, token
--- usage (with cache split), per-model cost breakdown (via get_entries, port
--- of the TUI's getUsageCostBreakdown), cache re-billed waste,
--- extension-recorded usage (custom entries, e.g. vision input-hook calls, in
--- a separate Extensions section), and context-window usage with a
--- threshold-colored bar.
--- Silent no-op without an active session (or when the given session's
--- process is not running); a failed get_entries degrades to the
--- session-stats-only view.
---@param session? pi.Session session to inspect (default: the current tab's)
function M.session_stats(session)
    local Sessions = require("pi.sessions.manager")
    if session == nil then
        session = Sessions.get()
    end
    if not session or not session.rpc:is_running() then
        return
    end

    local Stats = require("pi.stats")
    local Dialog = require("pi.ui.dialog")
    local Notify = require("pi.notify")

    local stats ---@type table?
    local breakdown ---@type pi.StatsCostEntry[]?
    local cache_waste ---@type pi.StatsCacheWaste?
    local extension_usage ---@type pi.StatsExtensionUsage[]?
    --- Backend sessionName from get_state, or nil when unset.
    local session_name ---@type string?
    --- First user message fallback from get_entries.
    local first_message ---@type string?
    --- True once get_state has answered (or could not be sent), so the dialog
    --- never waits forever on a missing/failed title response.
    local title_ready = false

    local function try_show()
        if stats == nil or breakdown == nil or cache_waste == nil or extension_usage == nil or not title_ready then
            return
        end
        local title = session_name
        if type(title) ~= "string" or title == "" then
            title = first_message
        end
        if type(title) ~= "string" or title == "" then
            title = "(unnamed)"
        end
        local rendered = Stats.render_stats(stats, breakdown, cache_waste, extension_usage, title)
        vim.schedule(function()
            Dialog.info({
                title = "Pi Session Stats",
                lines = rendered.lines,
                highlights = rendered.highlights,
            })
        end)
    end

    -- The title lives in get_state (get_session_stats has no sessionName).
    -- Failure or an unset name degrades to the first-message fallback.
    local name_sent = session.rpc:send({ type = "get_state" }, function(res)
        vim.schedule(function()
            local data = res.success and res.data or nil
            local name = type(data) == "table" and data.sessionName or nil
            session_name = type(name) == "string" and name ~= "" and name or nil
            title_ready = true
            try_show()
        end)
    end)
    if not name_sent then
        title_ready = true
    end

    session.rpc:send({ type = "get_session_stats" }, function(res)
        vim.schedule(function()
            if not res.success then
                Notify.error("Failed to get session stats: " .. (res.error or "unknown error"))
                return
            end
            stats = res.data
            try_show()
        end)
    end)

    session.rpc:send({ type = "get_entries" }, function(res)
        vim.schedule(function()
            local entries = res.success and res.data and res.data.entries or {}
            breakdown = Stats.get_usage_cost_breakdown(entries)
            cache_waste = Stats.compute_cache_waste(entries)
            extension_usage = Stats.get_extension_usage(entries)
            first_message = Stats.first_user_message(entries)
            try_show()
        end)
    end)
end

--- Scroll the chat history by a number of lines.
--- Can be called from the prompt buffer to scroll without leaving it.
---@param direction "up"|"down"
---@param lines? integer lines to scroll (default 15)
function M.scroll_chat_history(direction, lines)
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:scroll_history(direction, lines)
    end
end

--- Scroll the chat history to the bottom (most recent message).
function M.scroll_chat_history_to_bottom()
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:scroll_history_to_bottom()
    end
end

--- Scroll the chat history to the first agent response in the latest user turn.
function M.scroll_chat_history_to_first_agent_response()
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:scroll_history_to_first_agent_response()
    end
end

--- Scroll the chat history to the last agent response in the latest user turn.
function M.scroll_chat_history_to_last_agent_response()
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:scroll_history_to_last_agent_response()
    end
end

--- Jump the chat history to the next or previous turn (a turn starts at its
--- user message).
---
--- The history window's cursor and viewport move; focus stays where it is, so
--- this is callable from the prompt buffer while typing. Past the last turn
--- `"next"` lands at the bottom and resumes following the stream. Default
--- bindings are `]]` / `[[` in the history *and* prompt buffers (normal mode).
---@param direction "next"|"prev" `"next"` moves forward, `"prev"` backward
---@param count? integer turns to move (default 1)
---@return boolean moved whether the cursor was moved
function M.goto_turn(direction, count)
    local session = require("pi.sessions.manager").get()
    if session then
        return session.chat:goto_turn(direction, count)
    end
    return false
end

--- Focus the chat history window.
function M.focus_chat_history()
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:focus_history()
    end
end

--- Open the file referenced on the chat-history line under the cursor in an
--- editor window (never a π panel). Handles tool path lines, @mentions with an
--- optional #L<line>, and path:line. Returns true when a file was opened.
---@return boolean
function M.goto_file_under_cursor()
    local session = require("pi.sessions.manager").get()
    if session then
        return session.chat:goto_path_at_cursor()
    end
    return false
end

--- Focus the chat prompt window.
function M.focus_chat_prompt()
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:focus_prompt()
    end
end

--- Focus the chat attachments window.
function M.focus_chat_attachments()
    local session = require("pi.sessions.manager").get()
    if session then
        session.chat:focus_attachments()
    end
end

--- Invoke an extension command on the current session.
--- Accepts with or without leading "/" (e.g. "toggle-auto-accept" or "/toggle-auto-accept").
---@param command string
function M.invoke(command)
    local session = require("pi.sessions.manager").get()
    if not session or not session.rpc:is_running() then
        require("pi.notify").warn("No active session")
        return
    end
    if command:sub(1, 1) ~= "/" then
        command = "/" .. command
    end
    session.rpc:send({ type = "prompt", message = command })
end

--- Return the list of file paths modified by edit/write tools during the current session.
--- Returns an empty table if no session is active or no files have been changed.
---@return string[]
function M.changed_files()
    local session = require("pi.sessions.manager").get()
    if not session then
        return {}
    end
    return vim.tbl_keys(session.changed_files)
end

function M.sub_new()
    require("pi.subsessions").sub_new()
end

function M.sub_switch()
    require("pi.subsessions").sub_switch()
end

function M.sub_parent()
    require("pi.subsessions").sub_parent()
end

function M.sub_close()
    require("pi.subsessions").sub_close()
end

--- View a sub-session in a read-only float viewer (:PiSubView).
function M.sub_view()
    require("pi.subsessions").sub_view()
end

return M
