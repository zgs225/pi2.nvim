---@alias pi.TabId integer Neovim tabpage handle

---@class pi.SessionAttention
---@field pending pi.AttentionEntry[]
---@field active? { id: string, kind: pi.AttentionKind } The request whose dialog is currently on screen: it is no longer queued, but the model is still blocked on it
---@field transition_seq? integer Hide queued entries with seq <= this while a session transition is in flight.

---@class pi.StartupAnnouncement
---@field lines string[]

---@class pi.SystemErrorEntry
---@field message string
---@field timestamp integer

---@class pi.ModelRef
---@field provider string
---@field id string

---@class pi.PinnedConfig
---@field model pi.ModelRef Model chosen in this session. Reapplied after `new_session` so model switches made in other sessions (which core persists to global settings) don't leak into this tab's next conversation.
---@field thinking_level? string Thinking level pinned for this session.

---@class pi.Session
---@field id string Session id from backend (`sessionId`) or JSONL header; temporary ids use the `tmp-` prefix until the backend reports the real id.
---@field attached_tab? pi.TabId Tab currently displaying this session (`nil` when detached or running in the background).
---@field tab? pi.TabId Alias for `attached_tab` (backward compatibility).
---@field rpc pi.Rpc
---@field chat? pi.Chat UI bound to this session while `attached_tab` is set; `nil` when detached.
---@field attention pi.SessionAttention
---@field pinned_config? pi.PinnedConfig Per-session model/thinking pin.
---@field pinned_model? pi.ModelRef Deprecated alias for `pinned_config.model`; kept in sync by `update_pinned_config`.
---@field parent_id? string Parent session id when this is a sub-session process.
---@field view_parent_id? string Parent id for breadcrumb navigation while viewing a child in the tab UI.
---@field lineage_id? string Stable parent key for sub-session manifest rows across /new and id migration.
---@field conversation_epoch? integer Incremented on each /new in this tab; sub-sessions tag their parent_epoch.
---@field _detached_busy? boolean Session-level run is active until `agent_settled` (also when a chat is bound).
---@field _detached_compacting? boolean Compaction running (detached or captured on unbind).
---@field compaction pi.CompactionState Every compaction this session ran, with the numbers the panel reports (see `pi.compaction.state`).
---@field model_state? table Last `get_state` payload (model + context window), so a `compaction_end` can derive the budget without another round trip.
---@field _compaction_focus? string Focus text handed to the next `:PiCompact`, recorded on the compaction it lands in.
---@field _compaction_request? { cancelled: boolean } The `compact` request in flight: its callback consumes `cancelled` (an aborted request answers `success:false`), so a cancellation is never reported as a failure.
---@field _compaction_warned? table<string, boolean> Warn-once latches per session (`pathological`), so a refresh loop cannot spam the user.
---@field _detached_retrying? boolean Auto-retry backoff (detached or captured on unbind).
---@field _busy_started_at? integer Run clock (`vim.uv.hrtime()/1e9`); first `agent_start` of the run.
---@field _busy_verb? string Active-verb snapshot for view-switch restore.
---@field _turn_rate? pi.TurnRate Generation-speed meter of the current run (see `pi.turn_rate`), reset on every `agent_start`.
---@field _last_stop_reason? string Stop reason of the last assistant turn (`message_end`), reset on `agent_start`. The sub-session settle path reads it as the file-less fallback for a failed run.
---@field _last_error_message? string `errorMessage` of that turn when `_last_stop_reason` is `"error"`.
---@field _last_assistant_text? string Visible text of the last assistant message (`message_end`), reset on `agent_start`; empty string when the turn produced no text. Passed to the loop core on settle for `until_marker`.
---@field session_file? string Backend-reported session file path (from get_state responses). Lets the resume picker detect "still open in another tab" without extra RPC round-trips.
---@field startup_announcements table<string, pi.StartupAnnouncement> Extension startup data (keys ending with `:startup`) shown in the system preamble. Process-level: persists across session switches.
---@field system_errors pi.SystemErrorEntry[]
---@field cwd string Working directory the session runs in (anchor for changed_files paths, prompt history and diffs). A worktree session's cwd is its worktree path.
---@field _process_cwd? string Working directory the process was *deliberately* started in (explicit `opts.cwd`: worktree or sub-session). Distinct from `cwd`, which a resume may adopt from the session file when the process cwd is not fixed.
---@field worktree? { kind: "linked", name: string, path: string, repo_root?: string, base_sha?: string, mode?: string, forked_from?: table, [string]: any } Metadata of the linked git worktree this session runs in (managed by `pi.worktree`). Never the repository's main work tree (`kind == "main"`): that is an ordinary session whose `cwd` happens to be the main checkout.
---@field assigned_worktree? { kind: "linked", path: string, name?: string, repo_root?: string, git_dir?: string, common_dir?: string, base_sha?: string } Pre-existing linked worktree explicitly assigned to this child by its parent. Never owned by this session: no release, no bind, no resume rebind.
---@field forked_from? { session_id?: string, session_file?: string, worktree?: string } Source conversation for a worktree fork; surfaced by the sessions UI.
---@field _worktree_released? boolean True once release was dispatched for this session's worktree (guards close_session + process-exit double release).
---@field _worktree_lock_refreshed? boolean True once the worktree lock was relocked with the agent pid (guards the once-per-session relock in bind_session_worktree).
---@field changed_files table<string, true> Set of file paths modified by edit/write tools during the current session.
---@field _pending_file_change_args? table<string, table> Pending tool args by tool call id for file-changing tools.
---@field _tool_seq? integer Emission sequence of the last tool call this session handed out. Monotonic for the whole session (never reset per turn), so a stash left over from an earlier turn can never look newer than a later call.
---@field _tool_calls? table<string, { name: string?, seq: integer }> Running tool calls by `toolCallId`: the name they STARTED with and their emission sequence. Consumed by `tool_execution_end`, dropped on abort/process exit so it cannot leak.
---@field _todo_seq? integer Highest emission sequence whose todo result was applied to this session's mirror (I5: an earlier-emitted todo call finishing late must not overwrite a later one).
---@field _compaction_rebuilding? boolean True while compacted messages are being fetched/replayed.
---@field _view_rebuilding? boolean True while the tab UI is being rebound to this live session (no switch_session).
---@field _models_cache? { fetched_at: integer, list: table[] } Cached get_available_models result for provider-ambiguity detection (TTL-bounded).
---@field _startup_config_applied? boolean True once the fresh-session `models.default`/`models.thinking` apply was attempted (see `apply_startup_config`), so a second `get_state` never reapplies it.
---@field _compaction_event_queue? pi.RpcEvent[] Events received while compacted messages are being fetched/replayed.
---@field _view_event_queue? pi.RpcEvent[] Events received while a live view-switch is fetching/replaying messages.
---@field _loop_restore_done? boolean True once this conversation epoch's persisted loops were looked up/restored (or deliberately skipped).
---@field _loop_replay_pending? boolean True while a `load_session` message replay is in flight: loop restore waits for it.

---@class pi.SessionCreateOpts
---@field layout? pi.LayoutMode
---@field cwd? string Working directory for the new pi process (default: Neovim's cwd; a worktree path for worktree sessions).
---@field args? string[] Extra CLI args forwarded to the process (e.g. `{ "--fork", session_file }`).
---@field worktree? table Worktree metadata this session runs in (stored on `session.worktree`).
---@field assigned_worktree? table Pre-existing linked worktree assigned by the parent (stored on `session.assigned_worktree`; never released or bound).
---@field subagent? boolean false marks a child (sub-session) process for `create_detached`.
---@field tools? string[] Child tool allowlist (see `pi.SubagentConfig.tools`); nil inherits every tool.

local M = {}

local Rpc = require("pi.rpc")
local Chat = require("pi.ui.chat")
local Config = require("pi.config")
local Startup = require("pi.startup")
local TurnRate = require("pi.turn_rate")
local Notify = require("pi.notify")
local Attention = require("pi.attention")
local Dialog = require("pi.ui.dialog")
local Extension = require("pi.ui.extension")
local CommandsCache = require("pi.cache.commands")
local Tasks = require("pi.tasks")
local ResumeLayout = require("pi.sessions.resume_layout")
local CompactionState = require("pi.compaction.state")
local CompactionSettings = require("pi.compaction.settings")

---@class pi.StartupSection
---@field header string
---@field items string[]
---@field hl? string

---@param session pi.Session
---@param commands? pi.SlashCommand[]
local function show_startup_block(session, commands)
    if not session.chat then
        return
    end
    local sections = Startup.build_startup_sections(session, commands)
    session.chat:show_startup_block({ sections = sections, errors = session.system_errors })
end

--- Fetch commands and render the startup block on a session's chat.
---@param session pi.Session
local function fetch_commands_and_show_startup_block(session)
    CommandsCache.fetch(session.rpc, function(commands)
        show_startup_block(session, commands)
    end)
end

--- All live sessions keyed by session id (including detached/background processes).
---@type table<string, pi.Session>
local registry = {}

--- Chat UI instance per Neovim tabpage (view layer; rebindable across sessions).
---@type table<pi.TabId, pi.Chat>
local tab_chats = {}

--- Lightweight canonical-cwd reservation counts, held across the synchronous
--- window in which a child process is being started. Not an exclusive lock:
--- several children may share one worktree. Its only job is the release guard
--- (see `release_session_worktree`): an owner closing right as a spawn starts
--- must not delete the checkout before the new process is registered.
---@type table<string, integer>
local cwd_reservations = {}

--- Canonical form used by the reservation counter and its release guard.
---@param path string?
---@return string?
local function canonical_cwd_path(path)
    if type(path) ~= "string" or path == "" then
        return nil
    end
    return vim.fn.resolve(path)
end

--- Hold a canonical cwd while a child process is being registered.
---@param path string?
---@return string? key Canonical key (nil when the path was unusable).
function M.reserve_cwd(path)
    local key = canonical_cwd_path(path)
    if not key then
        return nil
    end
    cwd_reservations[key] = (cwd_reservations[key] or 0) + 1
    return key
end

--- Drop one reservation taken by `M.reserve_cwd`.
---@param path string?
function M.release_cwd(path)
    local key = canonical_cwd_path(path)
    if not key then
        return
    end
    local count = (cwd_reservations[key] or 0) - 1
    if count > 0 then
        cwd_reservations[key] = count
    else
        cwd_reservations[key] = nil
    end
end

--- True while `path` has an in-flight spawn/revive reservation.
---@param path string?
---@return boolean
function M.cwd_reserved(path)
    local key = canonical_cwd_path(path)
    return key ~= nil and (cwd_reservations[key] or 0) > 0
end

--- Which session id each tab's chat is currently bound to.
---@type table<pi.TabId, string>
local tab_session_id = {}

--- Monotonic counter for temporary session ids before the backend reports `sessionId`.
local next_temp_id = 0

--- Load a session file into an existing RPC process (defined below).
---@type fun(session: pi.Session, session_path: string, opts?: pi.LoadSessionOpts, callback?: fun(ok: boolean))
local load_session

---@return pi.TabId
local function current_tab()
    return vim.api.nvim_get_current_tabpage()
end

---@return string
local function alloc_temp_session_id()
    next_temp_id = next_temp_id + 1
    return ("tmp-%d"):format(next_temp_id)
end

--- Resolve the working directory a session process should start in.
--- Explicit cwd (a worktree path) wins; otherwise the process keeps the
--- historical behavior of inheriting Neovim's cwd.
---@param opts? pi.SessionCreateOpts
---@return string
local function resolve_session_cwd(opts)
    if opts and type(opts.cwd) == "string" and opts.cwd ~= "" then
        return opts.cwd
    end
    return vim.fn.getcwd()
end

--- Resolve the cwd a resumed session should anchor to.
---
--- A session file records the cwd it was created in, but a process that was
--- deliberately started in a specific directory (a worktree or a sub-session)
--- must keep *that* cwd: adopting the file's value there would create a ghost
--- cwd after a revive (the checkout moved/was recreated) and desync path
--- anchors from the running process. A cwd that no longer exists on disk is
--- never adopted.
---@param session pi.Session
---@param session_path string
---@return string?
local function resumed_session_cwd(session, session_path)
    local process_cwd = session._process_cwd
    if type(process_cwd) ~= "string" or process_cwd == "" then
        local worktree = session.worktree
        process_cwd = type(worktree) == "table" and worktree.path or nil
    end
    if type(process_cwd) ~= "string" or process_cwd == "" then
        local assigned = session.assigned_worktree
        process_cwd = type(assigned) == "table" and assigned.path or nil
    end
    if type(process_cwd) == "string" and process_cwd ~= "" then
        return vim.fn.isdirectory(process_cwd) == 1 and process_cwd or nil
    end

    local info = require("pi.sessions.history").parse(session_path)
    local file_cwd = info and info.cwd
    if type(file_cwd) == "string" and file_cwd ~= "" and vim.fn.isdirectory(file_cwd) == 1 then
        return file_cwd
    end
    return nil
end

--- A session owns a checkout only when its metadata describes a **linked**
--- worktree, so every side effect below (bind, `git worktree lock`, release)
--- goes through this gate.
---
--- `Worktree.detect` also answers for the repository's **main** work tree
--- (`kind == "main"`), and that table has a valid `path` but is not a worktree:
--- binding it writes pi2 metadata into the main `.git`, and `git worktree lock`
--- refuses the main working tree outright (`fatal: The main working tree cannot
--- be locked or unlocked`, exit 128). A nil/unknown `kind` is not a worktree
--- either — there is nothing to lock, release or bind.
---@param worktree any
---@return table? linked
local function linked_worktree(worktree)
    if type(worktree) ~= "table" or worktree.kind ~= "linked" then
        return nil
    end
    return worktree
end

--- Re-attach worktree metadata after a resume.
---
--- A session object loses its process-only metadata when its conversation is
--- replaced by a resumed file; if the resolved cwd is a linked worktree, the
--- worktree info must be re-detected (pure filesystem read) so that later
--- close/release and `pi.worktree_ship` still resolve their target. Without it
--- a resumed worktree session looked like an ordinary session (`worktree=nil`)
--- and was never released or shipped.
---@param session pi.Session
---@param cwd string?
---@return table?
local function rebind_resumed_worktree(session, cwd)
    if type(cwd) ~= "string" or cwd == "" or vim.fn.isdirectory(cwd) == 0 then
        return session.worktree
    end
    local ok, Worktree = pcall(require, "pi.worktree")
    if not ok or type(Worktree) ~= "table" or type(Worktree.detect) ~= "function" then
        return session.worktree
    end
    local detected = Worktree.detect(cwd)
    if type(detected) ~= "table" or detected.kind ~= "linked" then
        -- The resumed cwd is not a managed checkout (e.g. worktree → main):
        -- a worktree field left from the previous conversation would make
        -- release/`pi.worktree_ship` point at an unrelated checkout.
        session.worktree = nil
        return nil
    end
    session.worktree = detected
    return detected
end

--- Best-effort relock so the lock reason learns the *agent* pid.
---
--- The create-time lock can only record the Neovim pid; the agent process pid
--- exists only once the RPC child is running. `bind` runs on every
--- `refresh_state`, so `_worktree_lock_refreshed` keeps this to one relock per
--- session. A failure is a warning only — the create-time lock still protects
--- the checkout, so it must never break the session.
--- Contract: `Worktree.lock(info, { session_id, pid }, cb)` with `cb(ok, err)`.
---@param session pi.Session
---@param worktree pi.WorktreeInfo
---@param id string
local function relock_session_worktree(session, worktree, id)
    if session._worktree_lock_refreshed then
        return
    end
    -- A borrowed checkout is never relocked: its lock is not ours.
    if type(session.assigned_worktree) == "table" then
        return
    end
    local job_id = type(session.rpc) == "table" and session.rpc._job_id or nil
    if type(job_id) ~= "number" then
        return
    end
    local ok_pid, pid = pcall(vim.fn.jobpid, job_id)
    if not ok_pid or type(pid) ~= "number" or pid <= 0 then
        return
    end
    local ok, Worktree = pcall(require, "pi.worktree")
    if not ok or type(Worktree) ~= "table" or type(Worktree.lock) ~= "function" then
        return
    end
    session._worktree_lock_refreshed = true
    pcall(Worktree.lock, worktree, { session_id = id, pid = pid }, function(locked, err)
        if locked == nil and err then
            Notify.warn("worktree lock failed: " .. tostring(err))
        end
    end)
end

--- Publish the backend-assigned session id/file onto the session's worktree
--- metadata, so the worktree index can map worktree <-> session (for
--- `pi.worktree_*`, revive and the sessions list).
---
--- No-op for ordinary sessions and until both id and file are known. Lazy
--- pcall'd require keeps the manager independent of the worktree module's
--- load state (and lets specs stub it). Contract:
--- `Worktree.bind(info, { session_id, session_file }) -> ok, err`.
---@param session pi.Session
local function bind_session_worktree(session)
    -- An assigned worktree belongs to whoever created it: this child must never
    -- publish a session binding into its metadata (no bind, no release).
    if type(session.assigned_worktree) == "table" then
        return
    end
    local worktree = linked_worktree(session.worktree)
    if not worktree then
        return
    end
    local id = session.id
    if type(id) ~= "string" or id == "" or id:match("^tmp%-") then
        return
    end
    if type(session.session_file) ~= "string" or session.session_file == "" then
        return
    end
    local ok, Worktree = pcall(require, "pi.worktree")
    if not ok or type(Worktree) ~= "table" or type(Worktree.bind) ~= "function" then
        return
    end
    local ok_bind, bound, bind_err = pcall(Worktree.bind, worktree, {
        session_id = id,
        session_file = session.session_file,
    })
    if not ok_bind then
        Notify.warn("worktree bind failed: " .. tostring(bound))
    elseif bound == false and bind_err then
        Notify.warn("worktree bind failed: " .. tostring(bind_err))
    else
        relock_session_worktree(session, worktree, id)
    end
end

--- Two paths point at the same directory (normalizes symlinks and trailing
--- separators). Used by the release guard: a live session reached through a
--- symlinked/`~/` cwd must not be missed.
---@param a string?
---@param b string?
---@return boolean
local function same_path(a, b)
    if type(a) ~= "string" or a == "" or type(b) ~= "string" or b == "" then
        return false
    end
    if a == b then
        return true
    end
    return vim.fn.resolve(a) == vim.fn.resolve(b)
end

--- Another *live* session whose process runs in `path`.
---
--- A worktree must never be released under a session that still uses it as
--- cwd (a revived/reused child sharing the same checkout would lose its cwd
--- mid-run). The closing session itself is already removed from the registry
--- on every release path, so any hit here is a different process.
---@param session pi.Session
---@param path string
---@return pi.Session?
local function session_using_cwd(session, path)
    for _, other in pairs(registry) do
        if other ~= session and other.rpc and other.rpc:is_running() then
            local worktree = other.worktree
            local assigned = other.assigned_worktree
            if
                same_path(other.cwd, path)
                or same_path(other._process_cwd, path)
                or (type(worktree) == "table" and same_path(worktree.path, path))
                or (type(assigned) == "table" and same_path(assigned.path, path))
            then
                return other
            end
        end
    end
    return nil
end

--- Hand a closed session's worktree back to `pi.worktree` for cleanup.
---
--- Runs at most once per session, always after the process stopped (a
--- worktree must never be removed under a live cwd) and on the main loop (the
--- release side shells out to git). Ordinary sessions are a no-op, so the
--- old behavior is unchanged.
---
--- Ownership: the sessions manager is the release authority — every path that
--- closes a session (`close_session`, `M.stop`, `_process_exit`) funnels here,
--- with the once-only guard below. `pi.subsessions`/the reaper only release
--- worktrees no live session owns any more, and their late call is a no-op
--- here because the directory is already gone.
--- Contract: `Worktree.release(info, cb)` with `cb(removed, err)`.
---@param session pi.Session
local function release_session_worktree(session)
    -- Only an *owned* worktree is ever released. An explicitly assigned
    -- checkout belongs to the user/owner: stop, close, crash and the reaper
    -- must all leave it alone.
    if type(session.assigned_worktree) == "table" then
        return
    end
    local worktree = linked_worktree(session.worktree)
    if not worktree then
        return
    end
    if session._worktree_released then
        return
    end
    session._worktree_released = true
    local path = type(worktree.path) == "string" and worktree.path or nil
    vim.schedule(function()
        -- A concurrent/leftover release (subsessions close, reaper, or another
        -- instance) may already have removed the checkout: nothing left to do,
        -- and calling release would only report a spurious "kept" error.
        if path and vim.fn.isdirectory(path) == 0 then
            return
        end
        if path and M.cwd_reserved(path) then
            -- A spawn/revive is registering a child in this checkout right now
            -- (the live-session check cannot see it yet): keep it.
            return
        end
        if path and session_using_cwd(session, path) then
            -- A different live session still runs in this checkout: keep it.
            -- That session's own close will release it (or it legitimately
            -- outlives this one and keeps the directory).
            return
        end
        local ok, Worktree = pcall(require, "pi.worktree")
        if not ok or type(Worktree) ~= "table" or type(Worktree.release) ~= "function" then
            return
        end
        local ok_release, release_err = pcall(Worktree.release, worktree, function(removed, err)
            if removed == false then
                -- Dirty or ahead of its base: deliberately kept, nothing lost.
                -- The path is the actionable part for the user; the reason is
                -- only useful for debugging.
                Notify.info("Worktree kept" .. (path and (": " .. path) or "") .. (err and (" (" .. err .. ")") or ""))
            end
        end)
        if not ok_release then
            Notify.warn("worktree release failed: " .. tostring(release_err))
        end
    end)
end

--- Keep `pinned_model` in sync with `pinned_config.model` for callers not yet migrated.
---@param session pi.Session
---@param opts { model?: pi.ModelRef, thinking_level?: string }
function M.update_pinned_config(session, opts)
    if not opts.model and not opts.thinking_level then
        return
    end
    session.pinned_config = session.pinned_config or {}
    if opts.model then
        session.pinned_config.model = opts.model
        session.pinned_model = opts.model
    end
    if opts.thinking_level then
        session.pinned_config.thinking_level = opts.thinking_level
    end
end

---@param session pi.Session
---@param new_id string
local function migrate_session_id(session, new_id)
    if session.id == new_id then
        return
    end
    local old_id = session.id
    session.id = new_id
    registry[new_id] = session
    if old_id and registry[old_id] == session then
        registry[old_id] = nil
    end
    if session.attached_tab and tab_session_id[session.attached_tab] == old_id then
        tab_session_id[session.attached_tab] = new_id
    end
    require("pi.subsessions.manifest").bind_session_lineage(session, new_id)
    if old_id and old_id:match("^tmp%-") then
        -- Alias temporary session id to the real id so any stale references
        -- (e.g. aborts issued before migration) resolve to the real lineage.
        -- Never rewrite lineage mappings between two real ids.
        require("pi.subsessions.manifest").register_session_lineage(old_id, new_id)
    end
end

---@param rpc pi.Rpc
---@return pi.ChatAgent
local function make_agent(rpc)
    return {
        send = function(msg, callback)
            return rpc:send(msg, callback)
        end,
    }
end

--- Pin the run clock on first `agent_start`; later starts (retry, post-compaction) keep it.
---@param session pi.Session
local function mark_run_start(session)
    if type(session._busy_started_at) ~= "number" then
        session._busy_started_at = math.floor(vim.uv.hrtime() / 1e9)
    end
    session._detached_busy = true
end

--- Monotonic clock in seconds. The generation rate needs the sub-second
--- precision `mark_run_start`'s integer seconds deliberately drop.
---@return number
local function now_secs()
    return vim.uv.hrtime() / 1e9
end

--- The run's generation-speed meter, created on first use.
---@param session pi.Session
---@return pi.TurnRate
local function get_turn_rate(session)
    if not session._turn_rate then
        session._turn_rate = TurnRate.new()
    end
    return session._turn_rate
end

--- Authoritative end of the session-level run (`agent_settled` / process exit).
---@param session pi.Session
local function mark_run_end(session)
    session._busy_started_at = nil
    session._detached_busy = false
    session._detached_compacting = false
    session._detached_retrying = false
    session._busy_verb = nil
end

---@param session pi.Session
---@param status pi.Status?
local function set_chat_status(session, status)
    local chat = session.chat
    if not chat then
        return
    end
    chat:set_status(status, session._busy_started_at)
end

--- Ask the terminal status reporter to refresh (debounced/off the hot path).
local function notify_terminal_status()
    require("pi.terminal_status").schedule()
end

--- Remember compacting/retry/verb when unbinding. Busy + clock stay on the
--- session (event-driven); do not clear them from chat streaming state.
---@param session pi.Session
local function capture_detached_run_state(session)
    local chat = session.chat
    if not chat then
        return
    end
    session._detached_compacting = (chat.is_compacting and chat:is_compacting()) or false
    session._detached_retrying = (chat.is_retrying and chat:is_retrying()) or false
    local verb = chat.active_verb and chat:active_verb() or nil
    if type(verb) == "string" and verb ~= "" then
        session._busy_verb = verb
    end
    if (chat.is_streaming and chat:is_streaming()) or session._detached_retrying or session._detached_compacting then
        session._detached_busy = true
        if type(session._busy_started_at) ~= "number" then
            session._busy_started_at = math.floor(vim.uv.hrtime() / 1e9)
        end
    end
end

--- Notify the todo panel that a tab's viewed session changed (bind/detach):
--- an open panel in that tab re-renders under the newly viewed session's
--- state. Nil-safe and pcall'd like update_todo_mirror: the manager must
--- never depend on the todo module's load state, and a failing hook must
--- never break session binding.
---@param tab pi.TabId
local function notify_todo_view_changed(tab)
    local ok, err = pcall(function()
        require("pi.todo").on_viewed_session_changed(tab)
    end)
    if not ok then
        Notify.warn("todo panel view update failed: " .. tostring(err))
    end
end

--- Prune the todo panel's per-session state for a REMOVED session (closed or
--- process-exited). Detached-but-alive sessions keep their state — a
--- background child may still be writing todos. Nil-safe and pcall'd like
--- the other todo hooks.
---@param session pi.Session
local function prune_todo_state(session)
    local ok, err = pcall(function()
        require("pi.todo").on_session_closed(session)
    end)
    if not ok then
        Notify.warn("todo panel cleanup failed: " .. tostring(err))
    end
end

--- Reset the todo panel's per-session state when a session's conversation was
--- replaced (`new_session` or `load_session`). Detached-but-alive semantics do
--- not apply here: the conversation was replaced, so stale todos must be
--- dropped. Nil-safe and pcall'd like the other todo hooks.
---@param session pi.Session
local function reset_todo_state(session)
    local ok, err = pcall(function()
        require("pi.todo").on_conversation_replaced(session)
    end)
    if not ok then
        Notify.warn("todo panel reset failed: " .. tostring(err))
    end
end

--- Call an optional hook on the goal module, loading it only when the hook
--- actually fires. A missing module is not an error; a raising hook is
--- surfaced without breaking session teardown.
---@param hook string
---@param session pi.Session
---@param ... any
local function call_goal_hook(hook, session, ...)
    local ok, Goal = pcall(require, "pi.goal")
    if not ok or type(Goal) ~= "table" or type(Goal[hook]) ~= "function" then
        return
    end
    local call_ok, err = pcall(Goal[hook], session, ...)
    if not call_ok then
        Notify.warn("goal " .. hook .. " failed: " .. tostring(err))
    end
end

--- Prune the goal module's per-session state when a session is removed or its
--- process exits.
---@param session pi.Session
local function on_session_closed_goal_state(session)
    call_goal_hook("on_session_closed", session)
end

--- Normalize captured loop-store keys (`string`, `{ file?, fallback? }` or an
--- array) into an ordered list of key strings.
---@param keys any
---@return string[]
local function loop_key_list(keys)
    local list = {}
    if type(keys) == "string" then
        if keys ~= "" then
            list[1] = keys
        end
        return list
    end
    if type(keys) ~= "table" then
        return list
    end
    if type(keys.file) == "string" or type(keys.fallback) == "string" then
        if type(keys.file) == "string" and keys.file ~= "" then
            list[#list + 1] = keys.file
        end
        if type(keys.fallback) == "string" and keys.fallback ~= "" then
            list[#list + 1] = keys.fallback
        end
        return list
    end
    for _, key in ipairs(keys) do
        if type(key) == "string" and key ~= "" then
            list[#list + 1] = key
        end
    end
    return list
end

--- Snapshot the stable loop-store keys for a session without any filesystem I/O.
---@param session pi.Session?
---@return { file?: string, fallback?: string }?
local function capture_loop_keys(session)
    if type(session) ~= "table" then
        return nil
    end
    local ok, Store = pcall(require, "pi.loop_store")
    if not ok or type(Store) ~= "table" or type(Store.keys_for_session) ~= "function" then
        return nil
    end
    local ok_keys, keys = pcall(Store.keys_for_session, session)
    if not ok_keys or type(keys) ~= "table" then
        return nil
    end
    if type(keys.file) ~= "string" and type(keys.fallback) ~= "string" then
        return nil
    end
    return { file = keys.file, fallback = keys.fallback }
end

--- Stable file key for a session path without any filesystem I/O.
---@param session_path string?
---@return string?
local function loop_file_key(session_path)
    if type(session_path) ~= "string" or session_path == "" then
        return nil
    end
    local ok, Store = pcall(require, "pi.loop_store")
    if not ok or type(Store) ~= "table" or type(Store.file_key) ~= "function" then
        return nil
    end
    local ok_key, key = pcall(Store.file_key, session_path)
    if ok_key and type(key) == "string" then
        return key
    end
    return nil
end

--- Suspend a session's timed loops when the loop module is already loaded:
--- flush the persisted snapshot, then clear memory while keeping the file.
--- Loop support is lazy (it loads on /loop, :PiLoop or pi.loop_*), so session
--- teardown paths must never require it: sessions without loops pay nothing.
--- Idempotent; the loop core owns timer shutdown and UI sync.
---@param session pi.Session?
local function suspend_loop_state(session)
    if type(session) ~= "table" then
        return
    end
    local Loop = package.loaded["pi.loop"]
    if type(Loop) ~= "table" or type(Loop.suspend) ~= "function" then
        return
    end
    local ok, err = pcall(Loop.suspend, session)
    if not ok then
        Notify.warn("loop suspend failed: " .. tostring(err))
    end
end

--- Discard a session's loop state for a replaced conversation: clear memory and
--- delete the persisted keys belonging to the old epoch (`old_keys` captured
--- before any identity mutation). Without the loop core loaded, this deletes the
--- saved records directly from the loop store (disabled/no keys = zero I/O).
---@param session pi.Session?
---@param old_keys? string|string[]|{ file?: string, fallback?: string }
local function discard_loop_state(session, old_keys)
    if type(session) ~= "table" then
        return
    end
    local explicit = old_keys ~= nil
    local source = old_keys
    if not explicit then
        source = capture_loop_keys(session)
    end
    local list = loop_key_list(source)
    local Loop = package.loaded["pi.loop"]
    if type(Loop) == "table" and type(Loop.discard) == "function" then
        local arg = explicit and list or nil
        local ok, err = pcall(Loop.discard, session, arg)
        if not ok then
            Notify.warn("loop cleanup failed: " .. tostring(err))
        end
        return
    end
    if #list == 0 then
        return
    end
    local ok_store, Store = pcall(require, "pi.loop_store")
    if not ok_store or type(Store) ~= "table" or type(Store.delete) ~= "function" then
        return
    end
    if type(Store.enabled) == "function" then
        local ok_en, enabled = pcall(Store.enabled)
        if not ok_en or not enabled then
            return
        end
    end
    for _, key in ipairs(list) do
        local ok_del, del_ok = pcall(Store.delete, key)
        if not ok_del then
            Notify.warn("loop cleanup failed: " .. tostring(del_ok))
        end
    end
end

--- Restore persisted loops for a session once its identity is known and no
--- message replay/rebuild is in flight. Validates the stored record via
--- `pi.loop_store` (which quarantines corrupt/unsupported files) and lazily loads
--- `pi.loop` only when a record actually exists. Never restores without a bound
--- chat or before replay; never auto-opens a panel.
---@param session pi.Session?
local function maybe_restore_loop_state(session)
    if type(session) ~= "table" then
        return
    end
    if session._loop_restore_done then
        return
    end
    if session._loop_replay_pending or session._view_rebuilding or session._compaction_rebuilding then
        return
    end
    if not session.chat then
        return
    end
    local ok_store, Store = pcall(require, "pi.loop_store")
    if not ok_store or type(Store) ~= "table" then
        return
    end
    if type(Store.enabled) == "function" then
        local ok_en, enabled = pcall(Store.enabled)
        if not ok_en or not enabled then
            return
        end
    end
    if type(Store.keys_for_session) ~= "function" or type(Store.read) ~= "function" then
        return
    end
    local ok_keys, keys = pcall(Store.keys_for_session, session)
    if not ok_keys or type(keys) ~= "table" then
        return
    end
    local primary = type(keys.file) == "string" and keys.file ~= "" and keys.file or nil
    local fallback = type(keys.fallback) == "string" and keys.fallback ~= "" and keys.fallback or nil
    if not primary and not fallback then
        return
    end

    local LoopLoaded = package.loaded["pi.loop"]
    if type(LoopLoaded) == "table" and type(LoopLoaded.has_state) == "function" then
        local ok_has, has = pcall(LoopLoaded.has_state, session)
        if not ok_has then
            Notify.warn("loop restore check failed: " .. tostring(has))
            return
        end
        if has then
            session._loop_restore_done = true
            return
        end
    end

    local record = nil
    local owner_key = nil
    if primary then
        local ok_read, rec, kind = pcall(Store.read, primary)
        if not ok_read then
            Notify.warn("loop restore lookup failed: " .. tostring(rec))
            session._loop_restore_done = true
            return
        end
        if rec then
            record = rec
            owner_key = primary
        elseif kind == "disabled" then
            return
        elseif kind ~= nil and kind ~= "missing" then
            session._loop_restore_done = true
            return
        end
    end
    if not record and fallback then
        local ok_read, rec, kind = pcall(Store.read, fallback)
        if not ok_read then
            Notify.warn("loop restore lookup failed: " .. tostring(rec))
            session._loop_restore_done = true
            return
        end
        if rec then
            record = rec
            owner_key = fallback
            if primary and type(Store.write) == "function" then
                local ok_write, written = pcall(Store.write, primary, rec)
                if not ok_write then
                    Notify.warn("loop restore migration failed: " .. tostring(written))
                elseif written then
                    if type(Store.delete) == "function" then
                        pcall(Store.delete, fallback)
                    end
                    owner_key = primary
                end
            end
        elseif kind == "disabled" then
            return
        elseif kind ~= nil and kind ~= "missing" then
            session._loop_restore_done = true
            return
        end
    end
    if not record then
        session._loop_restore_done = true
        return
    end

    local ok_loop, Loop = pcall(require, "pi.loop")
    if not ok_loop or type(Loop) ~= "table" or type(Loop.restore) ~= "function" then
        Notify.warn("loop restore failed: " .. tostring(ok_loop and "pi.loop.restore unavailable" or Loop))
        session._loop_restore_done = true
        return
    end
    session._loop_restore_done = true
    local ok_restore, restored, _, err = pcall(Loop.restore, session, record, owner_key)
    if not ok_restore then
        Notify.warn("loop restore failed: " .. tostring(restored))
    elseif err then
        Notify.warn("loop restore failed: " .. tostring(err))
    end
end

--- Hand an authoritative settle to the loop core when it is already loaded.
--- Deferred one tick so a loop core that starts the next due round from this
--- callback does not re-enter event routing.
---@param session pi.Session
---@param info { aborted?: boolean, error?: boolean, error_message?: string, final_text?: string }
local function notify_loop_settled(session, info)
    local Loop = package.loaded["pi.loop"]
    if type(Loop) ~= "table" or type(Loop.on_session_settled) ~= "function" then
        return
    end
    vim.schedule(function()
        local current = package.loaded["pi.loop"]
        if type(current) ~= "table" or type(current.on_session_settled) ~= "function" then
            return
        end
        local ok, err = pcall(current.on_session_settled, session, info)
        if not ok then
            Notify.warn("loop settle handling failed: " .. tostring(err))
        end
    end)
end

--- Tell the loop core that a session-level busy state (compaction/retry)
--- ended, when it is already loaded. Deferred one tick so a loop core that
--- starts a due round from this callback does not re-enter event routing.
---@param session pi.Session
local function notify_loop_idle(session)
    local Loop = package.loaded["pi.loop"]
    if type(Loop) ~= "table" or type(Loop.on_session_idle) ~= "function" then
        return
    end
    vim.schedule(function()
        local current = package.loaded["pi.loop"]
        if type(current) ~= "table" or type(current.on_session_idle) ~= "function" then
            return
        end
        local ok, err = pcall(current.on_session_idle, session)
        if not ok then
            Notify.warn("loop idle handling failed: " .. tostring(err))
        end
    end)
end

--- Bind a tab's chat UI to a session process. Detaches any prior bindings on
--- either side without stopping RPC processes.
---@param session pi.Session
---@param chat pi.Chat
---@param tab pi.TabId
local function bind_chat_to_session(session, chat, tab)
    local prev_id = tab_session_id[tab]
    if prev_id and prev_id ~= session.id then
        local prev = registry[prev_id]
        if prev and prev.attached_tab == tab then
            capture_detached_run_state(prev)
            prev.attached_tab = nil
            prev.tab = nil
            prev.chat = nil
        end
    end

    local prev_tab = session.attached_tab
    if prev_tab and prev_tab ~= tab then
        if tab_session_id[prev_tab] == session.id then
            tab_session_id[prev_tab] = nil
        end
    end

    chat:bind_agent(make_agent(session.rpc))
    -- The tab now views a (possibly different-cwd) session: prompt history,
    -- drafts, tool-path shortening and diff anchors are workspace-scoped, so
    -- the chat must follow this session's cwd (worktree sessions have their
    -- own). Session creation already did this; view switches did not.
    -- Guarded because tests drive this with minimal chat shims; a real
    -- `pi.Chat` always implements set_cwd.
    if type(chat.set_cwd) == "function" then
        chat:set_cwd(session.cwd)
    end
    session.chat = chat
    session.attached_tab = tab
    session.tab = tab
    tab_chats[tab] = chat
    tab_session_id[tab] = session.id
    -- The tab's viewed session changed (viewed a child, switched back to the
    -- parent, ...): the todo panel re-renders under the NEW session's state
    -- (deferred inside the todo module).
    notify_todo_view_changed(tab)
end

--- Prune the task registry's per-session records when a session's tab is
--- torn down (TabClosed cleanup, session close/kill): the backend process
--- may outlive the tab, but its rows must not linger as zombies. Pcall'd
--- like prune_todo_state: a failing cleanup is surfaced, never swallowed,
--- and must not block teardown.
---@param session_id string?
local function remove_session_tasks(session_id)
    if not session_id then
        return
    end
    local ok, err = pcall(function()
        return Tasks.remove_session(session_id)
    end)
    if not ok then
        Notify.warn("task cleanup failed: " .. tostring(err))
    end
end

--- Detach a tab's chat from its session without stopping the backend process.
---@param tab pi.TabId
local function detach_tab(tab)
    local session_id = tab_session_id[tab]
    remove_session_tasks(session_id)
    if session_id then
        local session = registry[session_id]
        if session and session.attached_tab == tab then
            if not (session.rpc and session.rpc:is_running()) then
                Attention.clear_session(session)
            end
            suspend_loop_state(session)
            session.attached_tab = nil
            session.tab = nil
            session.chat = nil
        end
        tab_session_id[tab] = nil
    end

    local chat = tab_chats[tab]
    if chat then
        chat:hide()
        chat:clear()
        -- Release the checkout watcher (`HEAD` fs_event) with the tab: the uv
        -- handle would otherwise outlive the chat it belongs to.
        pcall(chat.dispose, chat)
        tab_chats[tab] = nil
    end
    -- The tab no longer views any session: an open todo panel in it
    -- re-renders under "no session" (closes when auto-opened, placeholder
    -- when manual; deferred inside the todo module).
    notify_todo_view_changed(tab)
end

---@param session pi.Session
---@param state table? get_state response data
local function capture_session_id(session, state)
    if type(state) ~= "table" then
        return
    end
    local id = state.sessionId
    if (not id or id == "") and type(state.sessionFile) == "string" and state.sessionFile ~= "" then
        local info = require("pi.sessions.history").parse(state.sessionFile)
        id = info and info.id
    end
    if type(id) ~= "string" or id == "" then
        return
    end
    migrate_session_id(session, id)
end

--- Events we've reviewed and deliberately choose not to handle.
--- turn_start/turn_end: TUI doesn't handle them; lifecycle is fully
--- covered by message_start / message_end / agent_end.
--- thinking_level_changed: pi.nvim refreshes state through command
--- callbacks; this is a redundant notification.
---@type table<string, true>
local ignored_events = {
    turn_start = true,
    turn_end = true,
    thinking_level_changed = true,
}

--- Lifecycle transitions the sessions overview (:PiSessions) tracks. The
--- list module coalesces redraws and is a no-op while no list window is
--- visible, so this stays cheap on the hot path.
---@type table<string, true>
local sessions_list_events = {
    agent_start = true,
    agent_end = true,
    agent_settled = true,
    compaction_start = true,
    compaction_end = true,
    auto_compaction_start = true,
    auto_compaction_end = true,
    _process_exit = true,
}

---@type fun(session: pi.Session, result: table, will_retry: boolean)?
local rebuild_after_compaction

---@type fun(session: pi.Session, flush_queue?: boolean, will_retry?: boolean)?
local finish_compaction_rebuild

---@type fun(session: pi.Session)?
local finish_view_rebuild

---@param session pi.Session
local function restore_active_agent_status(session)
    local chat = session.chat
    if not chat then
        return
    end
    -- Compaction/retry cleanup can fire after agent_end (between turns).
    -- Only restore the spinner if an agent loop is still active.
    local active_verb = chat:active_verb()
    if active_verb then
        chat:set_status({ type = "agent", text = active_verb .. "…" }, session._busy_started_at)
    else
        chat:set_status(nil)
    end
end

-- ============================================================================
-- Compaction wiring
-- ============================================================================

--- The session's compaction state, created on first use: sessions assembled by
--- tests or by a shim path do not have to carry one.
---@param session pi.Session
---@return pi.CompactionState
local function compaction_state(session)
    if not session.compaction then
        session.compaction = CompactionState.new()
    end
    return session.compaction
end

--- Derive the session's compaction budget from the last `get_state` payload and
--- push it to the chat UI.
---
--- Called on every `refresh_state` and after every `compaction_end`. The window
--- comes from the cached payload (no RPC round trip: the compaction path is
--- already busy rebuilding the transcript), and the reserve/keep values from
--- pi's own settings files, which `pi.compaction.settings` caches per file
--- stamp.
---@param session pi.Session
---@return pi.CompactionBudget? budget `nil` when the window is unknown
local function push_budget(session)
    local state = session.model_state
    local model = type(state) == "table" and state.model or nil
    local window = tonumber(type(model) == "table" and model.contextWindow or nil)
    local effective = CompactionSettings.resolve(
        session.cwd or session._process_cwd,
        type(model) == "table" and model.provider or nil,
        type(model) == "table" and model.id or nil
    )
    local budget = CompactionSettings.budget(effective, window)
    -- The cast keeps this file lintable while `Chat:set_compaction_budget` is
    -- owned by the chat-UI task; the call is nil-guarded either way.
    local chat = session.chat --[[@as any]]
    if chat and chat.set_compaction_budget then
        chat:set_compaction_budget(budget)
    end
    return budget
end

--- Warn once per session when the compaction settings cannot cut anything
--- (`keepRecentTokens` at or above the auto-compaction threshold, pi #12076).
---
--- Invalid settings are deliberately silent here: `pi.compaction.settings`
--- already reports the offending dotted path once per file stamp, and blaming
--- the same typo twice is noise.
---@param session pi.Session
---@param budget pi.CompactionBudget?
local function warn_budget_once(session, budget)
    if type(budget) ~= "table" or not budget.pathological then
        return
    end
    session._compaction_warned = session._compaction_warned or {}
    if session._compaction_warned.pathological then
        return
    end
    session._compaction_warned.pathological = true
    local format_tokens = require("pi.stats").format_tokens
    Notify.warn(
        "Compaction cannot cut anything: keepRecentTokens ("
            .. format_tokens(budget.keep)
            .. ") ≥ the compaction budget ("
            .. format_tokens(budget.threshold)
            .. " tokens). Lower compaction.keepRecentTokens in pi settings or use a larger context window."
    )
end

--- Warn once per session when compactions keep firing without freeing context:
--- a giant tool output or file read is refilling the window faster than the
--- compactor can cut it. The message quotes the exact occupancy the detector
--- judged on, so the user can see which side is growing.
---@param session pi.Session
local function warn_thrash(session)
    local state = session.compaction
    if not state or state.warned_thrash then
        return
    end
    local thrash = CompactionState.thrash(state)
    if not thrash then
        return
    end
    state.warned_thrash = true
    local format_tokens = require("pi.stats").format_tokens
    local records = state.records
    local recent = {} ---@type string[]
    for index = math.max(1, #records - 2), #records do
        recent[#recent + 1] = format_tokens(records[index].tokens_before)
    end
    Notify.warn(
        "Compaction is not freeing context (last "
            .. thrash.count
            .. ": "
            .. table.concat(recent, " → ")
            .. "). A giant tool output or file read may be refilling the window; run :PiCompact with a focus that drops it, or read in smaller chunks."
    )
end

--- One-line excerpt of a summarization error for the compaction status text.
---@param message string?
---@return string excerpt "" when there is nothing worth showing
local function short_error(message)
    if type(message) ~= "string" then
        return ""
    end
    local flat = vim.trim((message:gsub("%s+", " ")))
    if flat == "" then
        return ""
    end
    if vim.fn.strchars(flat) > 40 then
        flat = vim.fn.strcharpart(flat, 0, 39) .. "…"
    end
    return flat
end

--- Whether the summarization retry in flight belongs to the compaction status
--- (branch summaries run while the agent is idle and keep their own state).
---@param session pi.Session
---@param msg pi.RpcEvent
---@return boolean
local function is_compaction_retry(session, msg)
    local retry = session.compaction and session.compaction.retry
    local source = msg.source or (retry and retry.source)
    if source == "compaction" then
        return true
    end
    if source == "branchSummary" then
        return false
    end
    return session.chat ~= nil and session.chat:is_compacting() == true
end

--- Status text for a summarization retry: the attempt counter plus the
--- (truncated) provider error, so a stuck compaction explains itself instead of
--- spinning silently.
---@param retry pi.CompactionRetry
---@return string
local function retry_status_text(retry)
    local text = "summary retry " .. tostring(retry.attempt or 1)
    if retry.max_attempts then
        text = text .. "/" .. tostring(retry.max_attempts)
    end
    local excerpt = short_error(retry.error)
    if excerpt ~= "" then
        text = text .. " (" .. excerpt .. ")"
    end
    return text
end

--- One-line confirmation for the chat after a successful compaction:
--- `Compaction finished · 150k → 21k (est.)`.
---
--- The transcript block above records what happened; this line is the
--- completion signal, so a compaction that leaves the window showing the same
--- numbers does not read as a no-op (the block itself can sit above the
--- viewport after the rebuild). It is UI only: nothing is persisted, and a
--- resumed session still renders the block.
---@param result table compaction result from `compaction_end`
---@return string
local function compaction_finished_text(result)
    local format_tokens = require("pi.stats").format_tokens
    local segments = { "Compaction finished" }
    local before = tonumber(result.tokensBefore)
    local after = tonumber(result.estimatedTokensAfter)
    if before then
        local text = format_tokens(before)
        if after then
            text = text .. " → " .. format_tokens(after) .. " (est.)"
        end
        segments[#segments + 1] = text
    end
    return table.concat(segments, " · ")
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

---@param args table?
---@return string?
local function get_changed_file_path(args)
    if type(args) ~= "table" then
        return nil
    end
    local path = args.path or args.file_path or args.filePath
    if type(path) == "string" and path ~= "" then
        return path
    end
    return nil
end

---@param session pi.Session
---@param args table?
local function track_changed_file(session, args)
    local path = get_changed_file_path(args)
    if path then
        session.changed_files[path] = true
    end
end

--- Last emission sequence handed out to any session's tool call.
---
--- Deliberately shared across sessions, not per session: `pi.quickfix` keeps
--- ONE `last_applied_seq` (a Neovim instance has one quickfix list), so the
--- numbers have to stay comparable across tabs — a per-session counter would
--- let tab A's grep list block tab B's (whose seq would restart at 1). Every
--- session still sees strictly increasing values, so per-session ordering (the
--- todo mirror) is intact.
---@type integer
local tool_call_seq = 0

--- Take the next emission sequence for a tool call (I2: row order is emission
--- order, never completion order). Assigned on `tool_execution_start` arrival,
--- so the order survives out-of-order `tool_execution_end` events.
---@param session pi.Session
---@return integer
local function next_tool_seq(session)
    tool_call_seq = tool_call_seq + 1
    session._tool_seq = tool_call_seq
    return tool_call_seq
end

--- Remember a running tool call by `toolCallId` (I1: no "current tool"
--- singleton). `tool_execution_end` resolves the call through this stash, so
--- consumers are keyed by id and see the name the call STARTED with.
---@param session pi.Session
---@param tool_name string?
---@param tool_call_id string?
---@param seq integer
local function stash_tool_call(session, tool_name, tool_call_id, seq)
    if type(tool_call_id) ~= "string" or tool_call_id == "" then
        return
    end
    session._tool_calls = session._tool_calls or {}
    session._tool_calls[tool_call_id] = { name = tool_name, seq = seq }
end

--- Resolve and consume a stashed tool call.
---@param session pi.Session
---@param tool_call_id string?
---@return string? tool_name, integer? seq nil when the call has no stash (its
---   start was never seen: a replayed result or a missed event)
local function take_tool_call(session, tool_call_id)
    if type(tool_call_id) ~= "string" or tool_call_id == "" then
        return nil, nil
    end
    local stash = session._tool_calls
    if not stash then
        return nil, nil
    end
    local meta = stash[tool_call_id]
    if not meta then
        return nil, nil
    end
    stash[tool_call_id] = nil
    if next(stash) == nil then
        -- Do not leave an empty table behind: it is indistinguishable from a
        -- leak when someone reads `session._tool_calls` to debug.
        session._tool_calls = nil
    end
    return meta.name, meta.seq
end

--- A run that was aborted, or a process that is gone, can never complete its
--- in-flight tool calls: drop their stash so it cannot leak, and cancel this
--- session's unresolved blocking extension-UI requests.
---
--- Dropping the requests unblocks the backend (it is parked in `ctx.ui.*()`
--- until each request is answered, and those answers will never come) and frees
--- the single foreground dialog slot (I4) so another session's queued request
--- can open.
---@param session pi.Session
local function abandon_inflight_tool_calls(session)
    session._tool_calls = nil
    Attention.clear_session(session)
end

--- Mirror a todo tool result into the todo panel state (read-only; the panel
--- re-renders itself). Lazy requires keep the todo modules out of the hot
--- path for every other tool and avoid load-order/circular issues. A failing
--- hook must never break event routing.
---
--- The mirror is keyed per SESSION: the event is stored under the session the
--- event belongs to, and the tab's panel renders whichever session that tab
--- currently views. Detached sessions (owning no tab) are NOT skipped: their
--- todo state is stored under the session object itself and surfaces when
--- the session becomes the viewed session of a tab — deliberately NOT
--- falling back to the current tab (that fallback is exactly the
--- focus-keying bug 000c0ba fixed).
---@param session pi.Session? session the event belongs to; nil only from the
---   test hook (M._update_todo_mirror), which then keys to a shim session for
---   the current tab
---@param tool_name string?
---@param result any tool result message (details are read off result.details
--- or off result itself for replayed toolResult messages, which carry details
--- at the top level)
---@param seq? integer Emission sequence of the call this result belongs to, as
---   handed out at `tool_execution_start`. Omitted by callers without one
---   (replayed `toolResult` messages, which arrive in assistant source order,
---   and the test hook): those apply unconditionally, exactly as before.
local function update_todo_mirror(session, tool_name, result, seq)
    if type(tool_name) ~= "string" then
        return
    end
    local ok, err = pcall(function()
        local ToolUi = require("pi.todo.tool_ui")
        if not (type(ToolUi.is_todo_tool) == "function" and ToolUi.is_todo_tool(tool_name)) then
            return
        end
        -- I5 (deterministic ownership): the mirror belongs to the
        -- latest-EMITTED todo call of the session, never to whichever call
        -- happens to finish last. A late completion of an earlier-emitted call
        -- is ignored.
        if seq ~= nil and session and session._todo_seq ~= nil and seq < session._todo_seq then
            return
        end
        local details = ToolUi.result_details(result)
        if details and session then
            -- Keyed to the session OBJECT (per-session state): detached
            -- sessions store silently; auto-open only fires when this session
            -- is the viewed session of its tab (checked by the todo module).
            require("pi.todo").update_from_details(details, session)
            if seq ~= nil then
                session._todo_seq = seq
            end
        end
    end)
    if not ok then
        Notify.warn("todo panel update failed: " .. tostring(err))
    end
end

--- Forward one bg-tasks lifecycle payload to the task registry, stamped with
--- the owning session/tab so the registry (and the :PiTasks panel) can scope
--- rows per session. Shared by the live path (a pushed custom message) and
--- history replay, so a resumed session folds its transcript the way the
--- extension itself does and the two tables cannot disagree about a task's
--- command or state.
---@param details table pi2_bg_task payload (kind/taskId/command/...)
---@param timestamp integer? message timestamp (task start/end time)
---@param session_id string? owning session id (nil = unknown ownership)
---@param tab integer? owning tabpage handle (panel display)
---@return boolean consumed
local function apply_bg_task_event(details, timestamp, session_id, tab)
    if type(details) ~= "table" then
        return false
    end
    local ok, consumed = pcall(Tasks.handle_event, {
        type = "pi2_bg_task",
        details = details,
        timestamp = timestamp,
    }, session_id, tab)
    if not ok then
        Notify.warn("Background task event failed: " .. tostring(consumed))
        return false
    end
    return consumed == true
end

--- Fold a replayed `pi2_bg_task` record into the task registry. A transcript
--- record is not conversation content, so it renders nothing; but it is the only
--- place a task's command is written down, and a resumed session's history
--- re-renders `wait_task` / `stop_task` / `task_input` blocks from it. Without
--- this fold those blocks fall back to a bare task id (and the id of a task that
--- already exited in a previous pi process is exactly what a resumed session has
--- in front of it). `Tasks.absorb_entry` accepts every shape the extension has
--- written — a `custom` entry (current), a `custom_message` entry, or a
--- `get_messages` message (older sessions) — so one rule covers all of them.
--- Panel side effects (auto-open/auto-close) are deliberately skipped: replaying a
--- session must not pop panels.
---@param record table replayed message or decoded entry
---@param session_id string? owning session id
---@param tab integer? owning tabpage handle
local function fold_bg_task_record(record, session_id, tab)
    -- The dedupe (a repeated `started` must not un-finish a tracked row) and the
    -- registry call both live in pi.tasks, which the sub-session viewer calls
    -- too: one rule for the parent's transcript and a child's, so a task's
    -- command/state cannot differ between the two.
    -- A raise is downgraded to a warning, as in `apply_bg_task_event`: a
    -- replayed transcript must not break the rebuild it is part of.
    local ok, err = pcall(Tasks.absorb_entry, record, session_id, tab)
    if not ok then
        Notify.warn("Background task event failed: " .. tostring(err))
    end
end

--- Render the UI-only line(s) for a bg-tasks delivery report.
---
--- The `pi2_bg_task` message is model-facing: it lands in the transcript and in
--- the agent's context, and the frontend deliberately renders no custom message
--- as conversation content. This helper derives ONE dim line per reported task
--- from that same content (`pi.tasks_note`), so the user sees what the model was
--- told without anything being added to the context and without a second
--- delivery channel. Panel pings and other customTypes yield no lines, and a
--- detached session has no chat to draw into.
---
--- Runs on the RPC callback thread; rendering is scheduled inside the history.
---@param message table custom message object (role="custom")
---@param chat pi.Chat? owning chat (nil = detached session, nothing to draw)
local function render_bg_task_note(message, chat)
    if message.customType ~= "pi2_bg_task" or not chat then
        return
    end
    local ok, err = pcall(function()
        for _, line in ipairs(require("pi.tasks_note").lines(message.content)) do
            chat:append_system_note({ { line, "PiSystemNote" } })
        end
    end)
    if not ok then
        Notify.warn("Background task note failed: " .. tostring(err))
    end
end

--- Consume a pi2_bg_task custom message pushed by the bg-tasks extension:
--- forward the lifecycle event to the task registry, then act on the panel.
--- Terminal states surface through the panel row and the agent's own
--- triggerTurn report — no extra vim.notify on top. Runs on the RPC callback
--- thread: every user-facing touch (Notify) is vim.schedule'd.
---@param message table custom message object (role="custom", customType="pi2_bg_task")
---@param session_id string? owning session id (task ownership routing; nil = unknown)
---@param tab integer? owning tabpage handle (panel display)
local function handle_bg_task_message(message, session_id, tab)
    local details = message.details
    if type(details) ~= "table" then
        return
    end
    if not apply_bg_task_event(details, message.timestamp, session_id, tab) then
        return
    end
    local tasks_cfg = Config.options.tasks_panel or {}
    -- Auto-close: when the session's last background task reaches a terminal
    -- state, request the owning tab's panel to close. The panel defers while
    -- it (or one of its output views) has focus and flushes the close once
    -- focus leaves — never yank a panel the user is reading. pi.ui.tasks is
    -- lazy-required as in the auto-open path.
    if
        (
            details.kind == "completed"
            or details.kind == "failed"
            or details.kind == "stopped"
            or details.kind == "unknown"
        )
        and tab ~= nil
        and not Tasks.has_running(session_id)
    then
        local ok_close, TasksPanel = pcall(require, "pi.ui.tasks")
        if ok_close then
            vim.schedule(function()
                TasksPanel.request_auto_close(tab)
            end)
        end
    end
    -- Auto-open: when a background task starts in the tab the user is
    -- currently looking at, surface its panel (opt-in via
    -- tasks_panel.auto_open). pi.ui.tasks is lazy-required to keep the
    -- module graph acyclic (ui/tasks lazy-requires this manager).
    if details.kind ~= "started" or not tasks_cfg.auto_open then
        return
    end
    if tab == nil then
        return
    end
    if tab ~= vim.api.nvim_get_current_tabpage() then
        return
    end
    local ok_panel, Panel = pcall(require, "pi.ui.tasks")
    if not ok_panel or Panel.win(tab) then
        return
    end
    vim.schedule(function()
        -- Auto-open must not steal focus from whatever the user is doing
        -- (usually typing in the chat prompt): restore the window that was
        -- current when the event fired.
        local cur = vim.api.nvim_get_current_win()
        Panel.open()
        if vim.api.nvim_win_is_valid(cur) then
            pcall(vim.api.nvim_set_current_win, cur)
        end
    end)
end

--- Fold one `pi2_bg_task` record from a replay, containing a failure.
--- Consume a live `pi2_bg_tasks_snapshot` digest.
---
--- The extension appends it once per `session_start`, after folding the
--- transcript, because the per-task records are `custom` ENTRIES: a
--- `get_messages` replay projects entries to messages and drops them
--- (`sessionEntryToContextMessages`), so without the digest a resumed session
--- would rebuild no rows at all. Folded WITHOUT panel side effects — replaying a
--- session must not pop a panel — the same rule `fold_bg_task_record` follows.
---@param entry table decoded session entry (`type="custom"`)
---@param session_id string? owning session id
---@param tab integer? owning tabpage handle
local function handle_bg_task_snapshot(entry, session_id, tab)
    fold_bg_task_record(entry, session_id, tab)
end

--- Consume a live `entry_appended` event from the bg-tasks extension.
---
--- The panel's state channel is an extension ENTRY, not a message: core appends
--- an entry (and emits `entry_appended`) the moment it is written, while a
--- non-steering custom message is queued until the turn's next boundary — so a
--- task that exited during a long tool call kept reading "running" until that
--- turn ended. The model still hears about the exit through the delivery ladder
--- (a `pi2_bg_task` message), which this branch deliberately does not touch.
---@param entry table decoded session entry (`type="custom"`)
---@param session_id string? owning session id
---@param tab integer? owning tabpage handle
local function handle_bg_task_entry(entry, session_id, tab)
    if type(entry) ~= "table" or entry.type ~= "custom" then
        return
    end
    if entry.customType == "pi2_bg_tasks_snapshot" then
        handle_bg_task_snapshot(entry, session_id, tab)
        return
    end
    if entry.customType ~= "pi2_bg_task" or type(entry.data) ~= "table" then
        return
    end
    -- A transition is live: it goes through the same panel handling as the
    -- message path, so auto-open/auto-close keep working.
    handle_bg_task_message({ details = entry.data, timestamp = entry.timestamp }, session_id, tab)
end

---@param session pi.Session
---@param tool_name string?
---@param tool_call_id string?
---@param args any
local function stash_file_tool_args(session, tool_name, tool_call_id, args)
    if (tool_name ~= "edit" and tool_name ~= "write") or type(tool_call_id) ~= "string" or tool_call_id == "" then
        return
    end
    local decoded = normalize_tool_args(args)
    if not decoded then
        return
    end
    session._pending_file_change_args = session._pending_file_change_args or {}
    session._pending_file_change_args[tool_call_id] = decoded
end

--- Remember the backend's current session file path from a get_state
--- response, next to the model pin. The resume picker uses this to warn when
--- a picked conversation is still live in another tab.
---@param session pi.Session
---@param state table? get_state response data
local function capture_session_file(session, state)
    if type(state) == "table" and type(state.sessionFile) == "string" and state.sessionFile ~= "" then
        session.session_file = state.sessionFile
    end
end

--- Seconds the cached get_available_models result stays usable for the
--- provider-ambiguity check before a refetch.
local MODEL_LIST_TTL = 60

--- Reconcile the provider-ambiguity suffix shown by the statusline model
--- component against the backend model list. The list is fetched at most
--- once per TTL per session and cached; the push is keyed by provider/id so
--- the statusline drops it when the model switched while the fetch was in
--- flight. Failure is silent — the suffix just stays nil (bare model id).
---@param session pi.Session
---@param state table? get_state response data
local function refresh_model_ambiguity(session, state)
    local model = type(state) == "table" and state.model or nil
    if type(model) ~= "table" or type(model.id) ~= "string" or type(model.provider) ~= "string" then
        return
    end
    local Models = require("pi.models")
    local cache = session._models_cache
    if cache and type(cache.list) == "table" and os.time() - cache.fetched_at < MODEL_LIST_TTL then
        -- Cache usable only when it still covers the current model; a list
        -- from a different backend config (provider removed) must not decide.
        local covered = false
        for _, m in ipairs(cache.list) do
            if type(m) == "table" and m.id == model.id then
                covered = true
                break
            end
        end
        if covered then
            if session.chat then
                session.chat:set_model_ambiguity_for(
                    model.provider,
                    model.id,
                    Models.ambiguity_suffix(model, cache.list)
                )
            end
            return
        end
    end
    session.rpc:send({ type = "get_available_models" }, function(res)
        vim.schedule(function()
            local list = res.success and res.data and res.data.models or nil
            if type(list) ~= "table" then
                return
            end
            session._models_cache = { fetched_at = os.time(), list = list }
            if session.chat then
                session.chat:set_model_ambiguity_for(model.provider, model.id, Models.ambiguity_suffix(model, list))
            end
        end)
    end)
end

--- Fetch the backend state and update the status line.
---@param session pi.Session
function M.refresh_state(session)
    session.rpc:send({ type = "get_state" }, function(res)
        if res.success and res.data then
            vim.schedule(function()
                capture_session_id(session, res.data)
                capture_session_file(session, res.data)
                session.model_state = res.data
                bind_session_worktree(session)
                if session.chat then
                    session.chat:update_state(res.data)
                    refresh_model_ambiguity(session, res.data)
                end
                warn_budget_once(session, push_budget(session))
                maybe_restore_loop_state(session)
            end)
        end
    end)
end

--- Capture the backend's current model/thinking as this session's pinned config.
---@param session pi.Session
---@param state table? get_state response data
local function capture_config_pin(session, state)
    if type(state) ~= "table" then
        return
    end
    local model = state.model
    local thinking = state.thinkingLevel
    if type(model) == "table" and type(model.provider) == "string" and type(model.id) == "string" then
        M.update_pinned_config(session, {
            model = { provider = model.provider, id = model.id },
            thinking_level = type(thinking) == "string" and thinking or nil,
        })
    end
end

--- Apply the configured startup model / thinking level (`models.default`,
--- `models.thinking`) to a session that is starting fresh.
---
--- Only a fresh conversation is touched. A resumed session recorded its file
--- (`load_session`) before this first `get_state` and keeps the model stored in
--- it; a parent sub-session may already have pinned a model this session must
--- inherit; and `cli.args` can hand the engine `--continue`/`--resume`, which
--- starts on an existing conversation (its messages are already there).
---
--- The model goes first because the levels a model offers depend on it. Both
--- requests are fire-and-forget: a session start never waits for a config apply
--- and is never aborted by one; success is silent, a failure warns once.
---@param session pi.Session
---@param state table? get_state response data
local function apply_startup_config(session, state)
    if session._startup_config_applied then
        return
    end
    local models_cfg = Config.options.models or {}
    local default = models_cfg.default
    local thinking = models_cfg.thinking
    if type(default) ~= "string" or default == "" then
        default = nil
    end
    if type(thinking) ~= "string" or thinking == "" then
        thinking = nil
    end
    if (not default and not thinking) or (session.pinned_config and session.pinned_config.model) then
        return
    end
    -- A resumed session knows its file before its first get_state.
    if type(session.session_file) == "string" and session.session_file ~= "" then
        return
    end
    -- `--continue` / `--resume` in `cli.args`: the engine starts on a
    -- conversation that already has messages.
    if type(state) == "table" and type(state.messageCount) == "number" and state.messageCount > 0 then
        return
    end

    session._startup_config_applied = true
    local Thinking = require("pi.thinking")
    local function apply_thinking()
        if thinking then
            Thinking.apply_config(session, thinking)
        end
    end
    if not default then
        apply_thinking()
        return
    end
    require("pi.models").apply_default(session, default, apply_thinking)
end

--- Fetch current state, update the status line, and (re)capture the config pin.
--- Used where the backend's model is authoritative for this tab: session
--- creation (core resolves it from global settings) and session resume
--- (core restores it from the session file).
--- `opts.startup_config = false` marks a session whose model belongs to its
--- spawner instead of `models.default` (detached sub-sessions: the spawner's
--- `set_model` is already in flight when this get_state lands).
---@param session pi.Session
---@param opts? { startup_config?: boolean }
local function refresh_state_and_pin(session, opts)
    opts = opts or {}
    session.rpc:send({ type = "get_state" }, function(res)
        if res.success and res.data then
            vim.schedule(function()
                -- Before the captures below: they are what tells this first
                -- fresh get_state apart from a later one.
                if opts.startup_config ~= false then
                    apply_startup_config(session, res.data)
                end
                capture_config_pin(session, res.data)
                capture_session_id(session, res.data)
                capture_session_file(session, res.data)
                -- Cached only: deriving the budget here would read pi's
                -- settings on the session-creation path (see
                -- `tests/compaction_events_spec.lua`). A later refresh_state or
                -- the next compaction_end pushes it.
                session.model_state = res.data
                bind_session_worktree(session)
                if session.chat then
                    session.chat:update_state(res.data)
                    refresh_model_ambiguity(session, res.data)
                end
                maybe_restore_loop_state(session)
            end)
        end
    end)
end

--- Re-apply the session's pinned config after a `new_session`.
--- Core resolves a fresh session's model from global settings — i.e. the last
--- model selected in *any* session — so without this, another tab's model
--- switch would leak into this tab's next conversation. On failure the pinned
--- config is no longer usable (auth revoked, model gone): fall back silently
--- and resync the pin to the model core chose.
---@param session pi.Session
local function reapply_pinned_config(session)
    local pin = session.pinned_config
    if not pin or not pin.model then
        refresh_state_and_pin(session)
        return
    end

    local function after_model()
        if pin.thinking_level then
            local sent_level = session.rpc:send(
                { type = "set_thinking_level", level = pin.thinking_level },
                function(res)
                    vim.schedule(function()
                        if res.success then
                            M.refresh_state(session)
                        else
                            refresh_state_and_pin(session)
                        end
                    end)
                end
            )
            if not sent_level then
                refresh_state_and_pin(session)
            end
        else
            M.refresh_state(session)
        end
    end

    local sent = session.rpc:send(
        { type = "set_model", provider = pin.model.provider, modelId = pin.model.id },
        function(res)
            vim.schedule(function()
                if res.success then
                    after_model()
                else
                    refresh_state_and_pin(session)
                end
            end)
        end
    )
    if not sent then
        refresh_state_and_pin(session)
    end
end

--- Central event handler for a session.
--- Route a raw RPC event into the session's chat and companion modules.
--- Exposed (not just local) so the retry/abort wiring is unit-testable with a
--- fake session; the RPC handler calls it for every decoded message.
---@param session pi.Session
---@param msg pi.RpcEvent
---@return boolean handled
function M.handle_event(session, msg)
    local t = msg.type
    local chat = session.chat

    if sessions_list_events[t] then
        require("pi.ui.sessions").request_refresh()
    end

    local is_subagent_host = (t == "extension_ui_request" and msg.method == "select" and msg.title == "__pi_subagent__")

    -- Buffer inbound events while a get_messages replay is in flight
    -- (compaction rebuild or live view-switch). `response` and subagent host
    -- requests are excluded so RPC callbacks and subagent tunnel still fire.
    if (session._compaction_rebuilding or session._view_rebuilding) and t ~= "response" and not is_subagent_host then
        if t == "_process_exit" then
            if session._compaction_rebuilding and finish_compaction_rebuild then
                finish_compaction_rebuild(session, false)
            end
            if session._view_rebuilding and finish_view_rebuild then
                finish_view_rebuild(session)
            end
        else
            if session._view_rebuilding then
                session._view_event_queue = session._view_event_queue or {}
                session._view_event_queue[#session._view_event_queue + 1] = msg
            else
                session._compaction_event_queue = session._compaction_event_queue or {}
                session._compaction_event_queue[#session._compaction_event_queue + 1] = msg
            end
            return true
        end
    end

    local SubsessionViewer = package.loaded["pi.ui.subsession_viewer"]
    if
        SubsessionViewer
        and SubsessionViewer.is_open_for
        and SubsessionViewer.on_session_event
        and session.id
        and (
            SubsessionViewer.is_open_for(session.id)
            -- Object-identity gate: the viewed session's id can migrate
            -- (tmp-N -> real id) while the viewer stays open for that object.
            or (SubsessionViewer.is_open_for_session and SubsessionViewer.is_open_for_session(session))
        )
    then
        SubsessionViewer.on_session_event(session, msg)
    end

    if t == "agent_start" then
        mark_run_start(session)
        CompactionState.on_turn(compaction_state(session))
        -- A new run supersedes the previous turn's outcome.
        session._last_stop_reason = nil
        session._last_error_message = nil
        session._last_assistant_text = nil
        session._detached_retrying = false
        require("pi.terminal_status").on_run_start(session)
        -- A retry / post-compaction start begins a fresh speed measurement: the
        -- completion marker of the previous run was already written.
        get_turn_rate(session):reset()
        require("pi.ui.sessions").on_agent_start(session)
        if chat then
            chat:on_agent_start(nil, session._busy_started_at)
            session._busy_verb = chat:active_verb()
        end
    elseif t == "agent_end" then
        require("pi.ui.sessions").on_agent_end(session)
        CommandsCache.refresh(session.rpc)
        M.refresh_state(session)
        if chat then
            local rate = session._turn_rate and session._turn_rate:summary() or nil
            chat:on_agent_end(rate)
        end
    elseif t == "agent_settled" then
        -- Authoritative end of the session-level run: pi emits this only after
        -- no retry, compaction retry, or queued continuation remains. The
        -- compaction/retry branches above restore state piecemeal; this is the
        -- final fallback that converges any leftover spinner.
        mark_run_end(session)
        require("pi.terminal_status").on_run_settle(session, {
            aborted = msg.aborted == true or session._last_stop_reason == "aborted",
            error = session._last_stop_reason == "error",
            error_message = session._last_error_message,
        })
        if msg.aborted == true then
            -- The run ended because it was aborted (pi >= 1.1.0; older pi
            -- omits the flag and the message_end path above covers it):
            -- nothing queued can be answered any more.
            abandon_inflight_tool_calls(session)
        end
        if session.parent_id then
            -- `aborted` is authoritative on pi >= 1.1.0; older pi omits it, so
            -- the child settle path falls back to the session file's stop reason.
            require("pi.subsessions").on_child_settled(session, msg.aborted == true)
        end
        if chat then
            chat:set_status(nil)
        end
        if package.loaded["pi.loop"] then
            notify_loop_settled(session, {
                aborted = msg.aborted == true or session._last_stop_reason == "aborted",
                error = session._last_stop_reason == "error",
                error_message = session._last_error_message,
                final_text = session._last_assistant_text,
            })
        end
    elseif t == "message_update" then
        local event = msg.assistantMessageEvent
        if event then
            -- The run's generation rate is measured client-side (pi reports no
            -- throughput): the first streamed update of this message opens its
            -- decode window, `message_end` closes it. Every `message_update`
            -- counts as output — text, thinking and tool-call deltas all emit
            -- tokens — and the agent loop turns the provider's `start`/`done`
            -- into `message_start`/`message_end` instead of an update.
            get_turn_rate(session):on_update(now_secs())
            if event.type == "toolcall_end" then
                local tool_call = event.toolCall
                if type(tool_call) == "table" then
                    stash_file_tool_args(session, tool_call.name, tool_call.id, tool_call.arguments)
                end
            end
            if chat then
                if event.type == "thinking_start" then
                    chat:on_thinking_start()
                elseif event.type == "thinking_delta" then
                    chat:on_thinking_delta(event.delta or "")
                elseif event.type == "thinking_end" then
                    chat:on_thinking_end()
                elseif event.type == "text_delta" then
                    chat:on_thinking_end() -- no-op if not thinking
                    chat:on_text_delta(event.delta or "")
                end
                -- NOTE: Other sub-events stay intentionally ignored:
                --   toolcall_start/delta — we render on tool_execution_start.
                --   start, done — redundant with message_start/end.
                --   text_start, text_end — text_delta suffices.
            end
        end
    elseif t == "tool_execution_start" then
        local args = normalize_tool_args(msg.args) or msg.args
        -- Emission order for this call, taken at start arrival and stashed by
        -- `toolCallId`: downstream consumers (quickfix precedence, the todo
        -- mirror) must key on the call, not on which one finished last.
        local seq = next_tool_seq(session)
        stash_tool_call(session, msg.toolName, msg.toolCallId, seq)
        -- Stash args for file-changing tools; tool_execution_end doesn't carry args.
        stash_file_tool_args(session, msg.toolName, msg.toolCallId, args)
        if chat then
            chat:on_tool_start(msg.toolName or "tool", msg.toolCallId, args)
            -- Stash search-tool args so the quickfix list can be titled with the pattern.
            require("pi.quickfix").on_tool_start(msg.toolName, msg.toolCallId, args, seq)
        end
    elseif t == "tool_execution_end" then
        -- Capture the cwd at event time: the scheduled quickfix/reload work
        -- runs later and the session may have been rebound to another cwd
        -- (worktree fork/revive) by then.
        local session_cwd = session.cwd
        -- Resolved by `toolCallId`, with the name and emission seq recorded on
        -- start: ends arrive in completion order, the stash is what makes the
        -- downstream side effects deterministic anyway.
        local started_name, started_seq = take_tool_call(session, msg.toolCallId)
        if chat then
            -- pi 1.1.0+ carries the monotonic tool duration (ms) as a sibling
            -- of `result` on the event; forward it on the result table so the
            -- history renderer can show it without changing on_tool_end's
            -- signature. Absent on older pi — nothing is attached then.
            if type(msg.durationMs) == "number" and type(msg.result) == "table" then
                msg.result.durationMs = msg.durationMs
            end
            chat:on_tool_end(msg.toolName or "tool", msg.toolCallId, msg.result, msg.isError)
            vim.schedule(function()
                require("pi.quickfix").on_tool_end(msg.toolName, msg.toolCallId, msg.result, msg.isError, session_cwd)
            end)
        end
        update_todo_mirror(session, started_name or msg.toolName, msg.result, started_seq)
        if session._pending_file_change_args and not msg.isError then
            local args = session._pending_file_change_args[msg.toolCallId]
            track_changed_file(session, args)
            session._pending_file_change_args[msg.toolCallId] = nil
            local changed_path = get_changed_file_path(args)
            if changed_path then
                vim.schedule(function()
                    require("pi.reload").on_file_changed(changed_path, session_cwd)
                end)
            end
        end
    elseif t == "compaction_start" or t == "auto_compaction_start" then
        CompactionState.start(compaction_state(session), msg)
        session._detached_compacting = true
        if chat then
            chat:set_compacting(true)
            set_chat_status(session, { type = "compaction" })
        end
        notify_terminal_status()
    elseif t == "compaction_end" or t == "auto_compaction_end" then
        session._detached_compacting = false
        -- The record must exist before the rebuild replays the transcript: the
        -- replayed `<compaction>` message looks its record up by summary text
        -- and occupancy, so the history block can render the numbers only when
        -- `finish` already appended them.
        local record = CompactionState.finish(compaction_state(session), msg)
        if type(session._compaction_focus) == "string" then
            -- The session is authoritative for the focus the user asked for; the
            -- state's own value (from the start event's customInstructions) stays
            -- when the user gave none here.
            record.custom_instructions = session._compaction_focus
        end
        if type(msg.errorMessage) == "string" and msg.errorMessage ~= "" then
            require("pi.ui.sessions").mark_error(session)
        end
        if chat then
            if msg.aborted then
                -- Authoritative cancellation signal: pi reports the compaction
                -- as aborted before it answers the `compact` request, which
                -- comes back as `success:false` ("Compaction cancelled"). The
                -- request's callback consumes it, so an abort that did not go
                -- through `pi.compact_abort()` / `pi.abort()` is still not
                -- reported as a failure.
                if session._compaction_request then
                    session._compaction_request.cancelled = true
                end
                chat:set_compacting(false)
                restore_active_agent_status(session)
                -- A cancellation is not a failure: the user pressed the
                -- double-<Esc> gesture (or ran :PiCompactAbort), so the notice
                -- stays neutral instead of raising the error alarm.
                chat:add_notice("Compaction cancelled")
                chat:flush_compaction_queue(msg.willRetry == true)
            elseif type(msg.errorMessage) == "string" and msg.errorMessage ~= "" then
                chat:set_compacting(false)
                restore_active_agent_status(session)
                chat:on_error(msg.errorMessage, { pad_top = true, pad_bottom = true })
                chat:flush_compaction_queue(msg.willRetry == true)
            elseif type(msg.result) == "table" and rebuild_after_compaction then
                rebuild_after_compaction(session, msg.result, msg.willRetry == true)
            else
                chat:set_compacting(false)
                restore_active_agent_status(session)
                chat:flush_compaction_queue(msg.willRetry == true)
            end
        end
        warn_budget_once(session, push_budget(session))
        warn_thrash(session)
        notify_terminal_status()
        notify_loop_idle(session)
    elseif t == "auto_retry_start" then
        session._detached_retrying = true
        mark_run_start(session)
        if chat then
            chat:set_retrying(true)
            set_chat_status(session, { type = "agent", text = "Retrying…" })
        end
        notify_terminal_status()
    elseif t == "auto_retry_end" then
        session._detached_retrying = false
        if msg.success == false then
            require("pi.ui.sessions").mark_error(session)
            mark_run_end(session)
        end
        if chat then
            chat:set_retrying(false)
            if msg.success == false then
                chat:set_status(nil)
                chat:on_error(
                    "Retry failed after "
                        .. tostring(msg.attempt or 0)
                        .. " attempts: "
                        .. (msg.finalError or "Unknown error"),
                    { pad_top = true, pad_bottom = true }
                )
            else
                restore_active_agent_status(session)
            end
        end
        notify_terminal_status()
        notify_loop_idle(session)
    elseif t == "summarization_retry_scheduled" then
        -- Transient error while generating a compaction or branch summary.
        -- Compaction retries are already covered by the ongoing compaction
        -- status; branch summaries run while the agent is idle, so there is
        -- nothing to restore either way. Surface the error in debug mode only
        -- (on_error would render a scary red block for a transient hiccup).
        CompactionState.retry(compaction_state(session), msg)
        if chat and is_compaction_retry(session, msg) then
            set_chat_status(session, { type = "compaction", text = retry_status_text(session.compaction.retry) })
        end
        if Config.options.debug then
            vim.schedule(function()
                vim.notify(
                    "Summary retry scheduled (attempt "
                        .. tostring(msg.attempt or "?")
                        .. "/"
                        .. tostring(msg.maxAttempts or "?")
                        .. "): "
                        .. (msg.errorMessage or "unknown error"),
                    vim.log.levels.WARN,
                    { title = "pi" }
                )
            end)
        end
    elseif t == "summarization_retry_attempt_start" then
        CompactionState.retry(compaction_state(session), msg)
        if chat and msg.source == "branchSummary" then
            -- navigateTree summarization runs while the agent is idle: show a
            -- lightweight busy state.
            chat:set_status({ type = "summary", text = "Summarizing branch…" })
        elseif chat and is_compaction_retry(session, msg) then
            -- A compaction retry re-runs the summariser while the user is
            -- staring at "Compacting…": show which attempt it is on and why.
            set_chat_status(session, { type = "compaction", text = retry_status_text(session.compaction.retry) })
        end
        notify_terminal_status()
    elseif t == "summarization_retry_finished" then
        -- Retry loop ended. During compaction, compaction_end restores the
        -- status; only the branchSummary state (agent idle) needs settling.
        CompactionState.retry(compaction_state(session), msg)
        if chat then
            if chat:is_compacting() then
                set_chat_status(session, { type = "compaction" })
            else
                restore_active_agent_status(session)
            end
        end
        notify_terminal_status()
    elseif t == "extension_ui_request" then
        vim.schedule(function()
            Extension.handle(session, msg)
        end)
    elseif t == "session_info_changed" then
        -- A child names itself (bundled title.ts → pi.setSessionName): a draft
        -- after its first turn, then one refinement when the run settles. Adopt
        -- that title as the child's manifest name so
        -- :PiSessions / the sub-session pickers show it instead of the task
        -- prefix; an explicitly supplied name is left alone. The manifest write
        -- lands before the list refresh on the next line picks it up.
        if session.parent_id then
            require("pi.subsessions").on_child_session_name(session, msg.name)
        end
        require("pi.ui.sessions").on_session_info_changed(session, msg.name)
    elseif t == "extension_error" then
        local extension_path = type(msg.extensionPath) == "string" and msg.extensionPath or "unknown extension"
        local extension_event = type(msg.event) == "string" and msg.event or "unknown event"
        local error_message = type(msg.error) == "string" and msg.error or "Unknown error"
        local formatted = "Extension error ("
            .. vim.fn.fnamemodify(extension_path, ":~:.")
            .. ", "
            .. extension_event
            .. "):\n"
            .. error_message
        session.system_errors = session.system_errors or {}
        session.system_errors[#session.system_errors + 1] = {
            message = formatted,
            timestamp = os.time() * 1000,
        }
        if chat then
            chat:on_system_error(formatted, { pad_top = true, pad_bottom = true })
        end
    elseif t == "_stderr" then
        if type(msg.message) == "string" and msg.message ~= "" then
            session.system_errors = session.system_errors or {}
            session.system_errors[#session.system_errors + 1] = {
                message = msg.message --[[@as string]],
                timestamp = os.time() * 1000,
            }
            if chat then
                chat:on_system_error(msg.message --[[@as string]], { pad_top = true, pad_bottom = true })
            end
        end
    elseif t == "_process_exit" then
        mark_run_end(session)
        notify_terminal_status()
        -- The process is gone: its queued dialogs can never be answered and
        -- its in-flight tool stash is dead weight.
        abandon_inflight_tool_calls(session)
        -- Crash vs intentional stop: close_session()/stop() unregister the
        -- session synchronously before the async on_exit dispatch, so a
        -- session still registered here died unexpectedly.
        local was_registered = session.id ~= nil and registry[session.id] ~= nil
        if session.id then
            registry[session.id] = nil
        end
        if was_registered and session.parent_id and session.id then
            -- Ordering matters: Batch.on_child_settled reads the manifest's
            -- `failed` status to settle the running batch item, so patch first.
            -- The workspace must be explicit: a crashed child may run in its
            -- own worktree cwd, while its manifest row lives in the parent's
            -- workspace (and Neovim's cwd is neither).
            local Manifest = require("pi.subsessions.manifest")
            Manifest.patch(
                session.id,
                { status = "failed", last_active_at = Manifest.iso_now() },
                Manifest.workspace(session)
            )
            require("pi.subsessions").on_child_settled(session)
        end
        if chat then
            vim.schedule(function()
                chat:set_status(nil)
                if Config.options.debug and msg.code ~= 0 and msg.code ~= 143 then
                    print("Process exited with code " .. (msg.code or "-"))
                end
            end)
        end
        -- The session object is gone from the registry; drop its todo state.
        prune_todo_state(session)
        on_session_closed_goal_state(session)
        suspend_loop_state(session)
        -- The process (and its cwd) is gone: hand the worktree back. The
        -- once-only guard makes this a no-op when close_session()/stop()
        -- already released it before the async exit dispatch arrived.
        release_session_worktree(session)
    elseif t == "response" then
        -- Normally handled by rpc:send() one-shot callbacks. Late error
        -- responses (e.g. async prompt failures like auth errors) arrive
        -- after the initial success response already consumed the callback.
        if msg.success == false then
            require("pi.ui.sessions").mark_error(session)
            if chat and type(msg.error) == "string" then
                chat:on_error(msg.error, { pad_top = true, pad_bottom = true })
            end
        end
        return false
    elseif t == "message_start" then
        local message = msg.message
        if type(message) == "table" and message.role == "custom" then
            -- Custom extension messages never render as a user/assistant block.
            -- The bg-tasks extension's pi2_bg_task lifecycle feeds the task
            -- registry (and the :PiTasks panel) instead, and its DELIVERY
            -- reports (completions, check-ins, the startup orphan summary)
            -- leave one dim UI-only line per task, derived from the very text
            -- the model already got. Other customTypes are dropped, matching
            -- the previous de-facto behavior.
            if message.customType == "pi2_bg_task" then
                handle_bg_task_message(message, session.id, session.attached_tab)
            end
            if message.customType == "pi2_goal_turn" then
                call_goal_hook("on_turn_message", session, message)
            end
            render_bg_task_note(message, chat)
        else
            if type(message) == "table" and message.role == "assistant" then
                -- The decode window opens on this message's first delta.
                get_turn_rate(session):on_message_start()
            end
            if chat then
                chat:on_message_start(msg)
            end
        end
    elseif t == "message_end" then
        require("pi.ui.sessions").on_message_end(session)
        local message = msg.message
        if type(message) == "table" and message.role == "assistant" then
            -- Mirror the turn outcome on the session: a detached child has no
            -- chat to hold it, and the sub-session settle path needs it even
            -- when the child runs without a session file.
            session._last_stop_reason = type(message.stopReason) == "string" and message.stopReason or nil
            -- Bank this message's output tokens against its decode window.
            -- Skipped for aborted/errored messages (see pi.turn_rate).
            get_turn_rate(session):on_message_end(message.usage, message.stopReason, now_secs())
            session._last_error_message = type(message.errorMessage) == "string"
                    and message.errorMessage ~= ""
                    and message.errorMessage
                or nil
            -- Capture visible assistant text only (text string/blocks; never
            -- thinking or toolCall) so a loop's until_marker can inspect the
            -- final answer on settle. Always assign, even when empty, so text
            -- from an earlier turn cannot linger.
            local content = message.content
            local text = ""
            if type(content) == "string" then
                text = content
            elseif type(content) == "table" then
                local parts = {}
                for _, block in ipairs(content) do
                    if type(block) == "table" and block.type == "text" and type(block.text) == "string" then
                        parts[#parts + 1] = block.text
                    elseif type(block) == "string" then
                        parts[#parts + 1] = block
                    end
                end
                text = table.concat(parts, "\n")
            end
            session._last_assistant_text = text
        end
        if type(message) == "table" and message.stopReason == "error" then
            require("pi.ui.sessions").mark_error(session)
        end
        if type(message) == "table" and message.role == "assistant" and message.stopReason == "aborted" then
            -- An abort kills every in-flight tool of the run (backend
            -- contract), so no dialog this session queued can still be
            -- answered: cancel them and free the foreground slot (I4).
            abandon_inflight_tool_calls(session)
        end
        if type(message) == "table" and message.role == "toolResult" and session._pending_file_change_args then
            local tool_call_id = message.toolCallId or message.toolUseId
            if type(tool_call_id) == "string" and tool_call_id ~= "" then
                if message.isError ~= true then
                    local args = session._pending_file_change_args[tool_call_id]
                    track_changed_file(session, args)
                end
                session._pending_file_change_args[tool_call_id] = nil
            end
        end
        if chat and not (type(message) == "table" and message.role == "custom") then
            chat:on_message_end(msg)
        end
    elseif t == "entry_appended" then
        -- Extension custom entries. bg-tasks owns two: the per-task panel
        -- records (appended the moment a task changes state, so :PiTasks no
        -- longer waits for a message the frontend only receives at the next turn
        -- boundary) and the once-per-session snapshot a resumed session rebuilds
        -- its rows from. Other extensions' entries (todo checkpoints, vision
        -- usage) are acknowledged here and handled where they are produced.
        local entry = msg.entry
        if type(entry) == "table" and entry.type == "custom" then
            if entry.customType == "pi2_bg_task" or entry.customType == "pi2_bg_tasks_snapshot" then
                handle_bg_task_entry(entry, session.id, session.attached_tab)
            elseif entry.customType == "pi2_goal_state" or entry.customType == "pi2_goal_digest" then
                call_goal_hook("on_entry", session, entry)
            end
        end
        return true
    elseif t == "tool_execution_update" then
        if chat then
            chat:on_tool_update(msg.toolName or "tool", msg.toolCallId, msg)
        end
    elseif t == "queue_update" then
        if chat then
            chat:on_queue_update(msg)
        end
    elseif t == "bash_execution_update" then
        if chat then
            chat:on_bash_update(msg.id, msg.delta or "")
        end
    elseif ignored_events[t] then
        return true
    else
        Rpc.log_unhandled(t)
        return false
    end

    return true
end

---@param session pi.Session
---@param flush_queue? boolean default true
---@param will_retry? boolean
finish_compaction_rebuild = function(session, flush_queue, will_retry)
    local queued = session._compaction_event_queue or {}
    session._compaction_event_queue = {}
    session._compaction_rebuilding = false
    local chat = session.chat
    if not chat then
        for _, queued_msg in ipairs(queued) do
            M.handle_event(session, queued_msg)
        end
        notify_loop_idle(session)
        return
    end
    chat:set_compacting(false)
    restore_active_agent_status(session)
    if flush_queue ~= false then
        session.chat:flush_compaction_queue(will_retry == true)
    end

    for i, queued_msg in ipairs(queued) do
        if session._compaction_rebuilding then
            local active_queue = session._compaction_event_queue or {}
            for j = i, #queued do
                active_queue[#active_queue + 1] = queued[j]
            end
            session._compaction_event_queue = active_queue
            return
        end
        M.handle_event(session, queued_msg)
    end
    notify_loop_idle(session)
end

---@param session pi.Session
local function restore_view_run_state(session)
    local chat = session.chat
    if not chat then
        return
    end
    local start_time = session._busy_started_at
    if session._detached_compacting then
        chat:set_compacting(true)
        chat:set_status({ type = "compaction" }, start_time)
    elseif session._detached_retrying then
        chat:set_retrying(true)
        chat:set_status({ type = "agent", text = "Retrying…" }, start_time)
    elseif session._detached_busy then
        chat:restore_busy(session._busy_verb, start_time)
    else
        restore_active_agent_status(session)
    end
end

--- Drain events buffered during a live view-switch rebuild.
---@param session pi.Session
finish_view_rebuild = function(session)
    local queued = session._view_event_queue or {}
    session._view_event_queue = {}
    session._view_rebuilding = false
    restore_view_run_state(session)

    for i, queued_msg in ipairs(queued) do
        if session._view_rebuilding or session._compaction_rebuilding then
            local dest
            if session._view_rebuilding then
                dest = session._view_event_queue or {}
                session._view_event_queue = dest
            else
                dest = session._compaction_event_queue or {}
                session._compaction_event_queue = dest
            end
            for j = i, #queued do
                dest[#dest + 1] = queued[j]
            end
            return
        end
        M.handle_event(session, queued_msg)
    end
end

--- Get the session for the current tab. Returns nil if none exists.
---@return pi.Session?
function M.get()
    return M.get_for_tab(current_tab())
end

--- Get the session bound to a tabpage. Returns nil if none exists.
---@param tab pi.TabId
---@return pi.Session?
function M.get_for_tab(tab)
    local session_id = tab_session_id[tab]
    if session_id then
        return registry[session_id]
    end
    return nil
end

--- Remember the focus text a `:PiCompact` should hand the compactor.
---
--- Stored on the session so the compaction it starts can record it, and on the
--- state so the dialog can offer it again. Blank text clears the pending focus.
---@param session pi.Session
---@param text string?
function M.set_compaction_focus(session, text)
    if not session then
        return
    end
    local focus = type(text) == "string" and text ~= "" and text or nil
    session._compaction_focus = focus
    CompactionState.set_focus(compaction_state(session), focus)
end

--- The compaction state of a session (default: the current tab's session).
---@param session pi.Session?
---@return pi.CompactionState?
function M.get_compaction_state(session)
    session = session or M.get()
    if not session then
        return nil
    end
    return session.compaction
end

--- List sessions currently attached to a tab, in tabline order.
---
--- Tabpage handles reflect creation order, not position: a tab created while
--- tab 1 is current lands between tabs 1 and 2, and :tabmove reorders tabs
--- without touching handles. Sorting by handle would therefore disagree with
--- the tabline; rank by the visual order of nvim_list_tabpages() instead.
---@return pi.Session[]
function M.list()
    ---@type table<pi.TabId, integer> visual position per tab
    local rank = {}
    for i, tab in ipairs(vim.api.nvim_list_tabpages()) do
        rank[tab] = i
    end
    ---@type pi.Session[]
    local result = {}
    for _, session in pairs(registry) do
        -- A session whose tabpage is already gone is not shown: `cleanup()` runs
        -- on `vim.schedule`, so a just-closed tab would otherwise render a
        -- phantom row at the end (an unranked handle) until the next tick.
        if session.attached_tab and rank[session.attached_tab] then
            result[#result + 1] = session
        end
    end
    table.sort(result, function(a, b)
        return rank[a.attached_tab] < rank[b.attached_tab]
    end)
    return result
end

--- All live sessions in the registry (attached and detached).
---@return pi.Session[]
function M.list_all()
    ---@type pi.Session[]
    local result = {}
    for _, session in pairs(registry) do
        result[#result + 1] = session
    end
    return result
end

--- Look up a session by id.
---@param id string
---@return pi.Session?
function M.get_by_id(id)
    return registry[id]
end

--- Find a live session whose manifest lineage matches `lineage_id`.
--- Manifest child rows store `parent_id` as lineage, not necessarily the current registry id.
---@param lineage_id string
---@return pi.Session?
function M.find_by_lineage(lineage_id)
    if type(lineage_id) ~= "string" or lineage_id == "" then
        return nil
    end
    local Manifest = require("pi.subsessions.manifest")
    local target = Manifest.resolve_lineage(lineage_id) or lineage_id
    local direct = registry[lineage_id] or registry[target]
    if direct then
        return direct
    end
    for _, session in pairs(registry) do
        if Manifest.lineage_for_session(session) == target then
            return session
        end
    end
    return nil
end

--- Bind a tab's chat UI to a session process (for sub-session switching in later phases).
---@param session pi.Session
---@param chat pi.Chat
---@param tab pi.TabId
function M.bind_chat(session, chat, tab)
    bind_chat_to_session(session, chat, tab)
    require("pi.ui.sessions").request_refresh()
    notify_terminal_status()
end

--- Migrate or assign a session's registry id.
---@param session pi.Session
---@param id string
function M.ensure_id(session, id)
    migrate_session_id(session, id)
end

--- Create a background session process without binding a tab chat UI.
---@param tab pi.TabId RPC job identity (usually the parent's tab).
---@param opts? pi.SessionCreateOpts
---@return pi.Session?
function M.create_detached(tab, opts)
    opts = opts or {}
    local cwd = resolve_session_cwd(opts)
    local explicit_cwd = type(opts.cwd) == "string" and opts.cwd ~= ""
    local worktree = opts.worktree
    local assigned_worktree = opts.assigned_worktree
    local rpc = Rpc.new(tab)
    if
        not rpc:start({
            subagent = opts.subagent,
            tools = opts.tools,
            cwd = cwd,
            -- The extension channel only needs the directory the child runs
            -- in: an owned worktree or an explicitly assigned one.
            worktree_path = (type(worktree) == "table" and worktree.path)
                or (type(assigned_worktree) == "table" and assigned_worktree.path)
                or nil,
            extra_args = opts.args,
        })
    then
        return nil
    end

    ---@type pi.Session
    local session = {
        id = alloc_temp_session_id(),
        rpc = rpc,
        attention = { pending = {} },
        startup_announcements = {},
        system_errors = {},
        cwd = cwd,
        _process_cwd = explicit_cwd and cwd or nil,
        worktree = worktree,
        assigned_worktree = assigned_worktree,
        changed_files = {},
        compaction = CompactionState.new(),
    }

    registry[session.id] = session

    rpc:set_handler(function(msg)
        M.handle_event(session, msg)
    end)

    -- A detached child's model belongs to its spawner (sub-session pin or
    -- manifest config, sent right after this call): never `models.default`.
    refresh_state_and_pin(session, { startup_config = false })
    require("pi.ui.sessions").request_refresh()
    notify_terminal_status()
    return session
end

--- Stop a session process and remove it from the registry.
---@param session pi.Session
function M.close_session(session)
    local detached = false
    if session.attached_tab then
        detach_tab(session.attached_tab)
        detached = true
    end
    -- detach_tab already clears the tab's session tasks; the restored-view
    -- path has no tab to detach, so clear this session's tasks explicitly,
    -- keyed only by its id so the parent's tasks stay untouched.
    if not detached then
        remove_session_tasks(session.id)
    end
    Attention.clear_session(session)
    suspend_loop_state(session)
    -- Process first, worktree second: the backend's cwd must be gone before
    -- the directory is (see release_session_worktree's once-only guard, which
    -- also absorbs the later _process_exit dispatch).
    session.rpc:stop()
    if session.id then
        registry[session.id] = nil
    end
    prune_todo_state(session)
    on_session_closed_goal_state(session)
    release_session_worktree(session)
    require("pi.ui.sessions").request_refresh()
    notify_terminal_status()
end

---@class pi.LoadSessionOpts
---@field rebind_parent_context? boolean Reset lineage/view state for :PiResume (default true). Set false for sub-session switches.
---@field focus? boolean Focus the prompt after loading (default true). Set false to restore a
---   background tab's view without stealing focus.

--- Load a session file into an existing session (exported for sub-session switching).
---@param session pi.Session
---@param session_path string
---@param callback? fun(ok: boolean)
---@param opts? pi.LoadSessionOpts
function M.load_session_path(session, session_path, callback, opts)
    load_session(session, session_path, opts, callback)
end

--- Open a fresh session in a new tabpage (`:tabnew` then show).
--- Uses `layout.default` from config; no per-invocation layout override.
function M.new_tab()
    vim.cmd("tabnew")
    local session = M.get_or_create()
    if session then
        session.chat:ensure_shown_and_focus_prompt()
        -- Join the checkout's block instead of landing behind every other
        -- checkout's tabs — the same ordering model :PiSessions groups rows by.
        require("pi.sessions.tab_order").place_for(session)
    end
end

--- Take a pre-warmed `pi` process for this tab when the pool has one matching
--- the session's cwd/args, else nil (cold start).
---
--- The pool is optional: it is armed from `pi.setup` inside a pcall, so a
--- missing or broken `pi.prewarm` must degrade to a normal start instead of
--- breaking session creation.
---@param tab pi.TabId
---@param spec { cwd: string, worktree_path: string?, extra_args: string[]?, subagent: boolean?, tools: string[]? }
---@return pi.Rpc?
local function take_prewarmed_rpc(tab, spec)
    local ok, prewarm = pcall(require, "pi.prewarm")
    if not ok or type(prewarm) ~= "table" or type(prewarm.take) ~= "function" then
        return nil
    end
    local ok_take, rpc = pcall(prewarm.take, tab, spec)
    if not ok_take then
        return nil
    end
    return rpc
end

--- Get or create a session for the current tab.
---@param opts? pi.SessionCreateOpts
---@return pi.Session?
function M.get_or_create(opts)
    opts = opts or {}

    local tab = current_tab()

    local bound_id = tab_session_id[tab]
    if bound_id then
        local existing = registry[bound_id]
        if existing and existing.rpc:is_running() then
            return existing
        end
    end

    local cwd = resolve_session_cwd(opts)
    local explicit_cwd = type(opts.cwd) == "string" and opts.cwd ~= ""
    local worktree = opts.worktree
    -- A warm process is already started with exactly these arguments, so
    -- `rpc:start` below is a no-op for it (`_job_id` is set).
    local rpc = take_prewarmed_rpc(tab, {
        cwd = cwd,
        worktree_path = type(worktree) == "table" and worktree.path or nil,
        extra_args = opts.args,
        subagent = opts.subagent,
        tools = opts.tools,
    }) or Rpc.new(tab)

    if
        not rpc:start({
            cwd = cwd,
            worktree_path = type(worktree) == "table" and worktree.path or nil,
            extra_args = opts.args,
        })
    then
        Notify.error("Failed to start process")
        return nil
    end

    local layout = opts.layout or Config.resolve_default_layout_mode()

    local chat = tab_chats[tab]
    if not chat then
        chat = Chat.new(tab, layout, make_agent(rpc))
    else
        chat:bind_agent(make_agent(rpc))
    end

    ---@type pi.Session
    local session = {
        id = alloc_temp_session_id(),
        rpc = rpc,
        attention = { pending = {} },
        startup_announcements = {},
        system_errors = {},
        cwd = cwd,
        _process_cwd = explicit_cwd and cwd or nil,
        worktree = worktree,
        changed_files = {},
        compaction = CompactionState.new(),
    }

    registry[session.id] = session
    -- `bind_chat_to_session` already points the chat at this session's cwd
    -- (workspace-scoped prompt history / drafts / path shortening); calling
    -- `chat:set_cwd` again here only repeated that work.
    bind_chat_to_session(session, chat, tab)

    rpc:set_handler(function(msg)
        M.handle_event(session, msg)
    end)

    require("pi.ui.sessions").request_refresh()

    -- Fetch available /commands for completion, highlighting, and system info
    fetch_commands_and_show_startup_block(session)

    -- Fetch initial state for status line (model, thinking level) and
    -- capture the initial config pin.
    refresh_state_and_pin(session)

    notify_terminal_status()
    return session
end

--- Stop the current tab's session process and detach its chat.
function M.stop()
    local tab = current_tab()
    local session_id = tab_session_id[tab]
    if not session_id then
        return
    end
    local session = registry[session_id]
    if not session then
        return
    end

    -- A tab viewing a child keeps its parent: restore the parent binding before
    -- stopping the child, then leave the tab (and its chat) alone.
    local restored = false
    if session.view_parent_id then
        restored = require("pi.subsessions").restore_parent_view(session, { focus = false }) == true
    end

    Attention.clear_session(session)
    suspend_loop_state(session)
    -- Same ordering/once-only contract as close_session: the process stops
    -- first, then its worktree is handed off for cleanup.
    session.rpc:stop()
    if restored then
        remove_session_tasks(session.id)
    else
        detach_tab(tab)
    end
    registry[session_id] = nil
    prune_todo_state(session)
    on_session_closed_goal_state(session)
    release_session_worktree(session)
    require("pi.ui.sessions").request_refresh()
    notify_terminal_status()
end

---@param session pi.Session
local function start_new_session(session)
    if
        not session.attached_tab
        or tab_session_id[session.attached_tab] ~= session.id
        or not session.rpc:is_running()
    then
        return
    end
    local old_keys = capture_loop_keys(session)

    Attention.begin_session_transition(session)
    local sent = session.rpc:send({ type = "abort" }, function(abort_res)
        if not abort_res.success then
            vim.schedule(function()
                Attention.end_session_transition(session, false)
                Notify.error(abort_res.error or "Failed to abort current session")
            end)
            return
        end
        -- Bump the goal replacement watermark before the new conversation can
        -- emit any entry_appended digest.
        call_goal_hook("on_conversation_started", session)
        local sent_new = session.rpc:send({ type = "new_session" }, function(res)
            local data = res.data or {}
            vim.schedule(function()
                if not res.success then
                    Attention.end_session_transition(session, false)
                    Notify.error(res.error or "Failed to start new session")
                    return
                end
                if data.cancelled then
                    Attention.end_session_transition(session, false)
                    Notify.warn("New session was cancelled")
                    return
                end
                Attention.end_session_transition(session, true)
                require("pi.subsessions").on_parent_new_conversation(session)
                require("pi.ui.sessions").invalidate(session)
                require("pi.ui.sessions").clear_flags(session)
                require("pi.ui.sessions").request_refresh()
                reset_todo_state(session)
                -- The goal mirror is refreshed by the backend extension's
                -- `session_start` digest; the replacement watermark keeps a
                -- digest that already arrived for this new conversation alive,
                -- while clearing a stale mirror when the extension is disabled
                -- or missing (no digest ever comes).
                call_goal_hook("on_conversation_replaced", session)
                -- A fresh conversation never inherits or restores the old
                -- conversation epoch's loops: delete the saved record.
                session._loop_restore_done = true
                session._loop_replay_pending = nil
                discard_loop_state(session, old_keys or {})
                session.startup_announcements = {}
                session.system_errors = {}
                session.changed_files = {}
                session._pending_file_change_args = nil
                session.chat:clear()
                reapply_pinned_config(session)
                fetch_commands_and_show_startup_block(session)
                M.refresh_state(session)
            end)
        end)
        if not sent_new then
            vim.schedule(function()
                Attention.end_session_transition(session, false)
            end)
        end
    end)
    if not sent then
        Attention.end_session_transition(session, false)
    end
end

--- Run `start_new_session` on `session`, prompting when the agent is streaming.
---@param session pi.Session
local function new_session_with_confirm(session)
    if not session.chat:is_streaming() then
        start_new_session(session)
        return
    end

    Dialog.confirm({
        title = "Start new session?",
        message = "This opens a fresh session. You can resume the current conversation later.",
    }, function(confirmed)
        if not confirmed then
            return
        end
        start_new_session(session)
    end)
end

--- Start a new conversation in the current tab's session.
function M.new_session()
    local session = M.get()
    if not session or not session.rpc:is_running() then
        return
    end

    if session.view_parent_id then
        require("pi.subsessions").switch_to_parent(function(ok, err)
            if not ok then
                Notify.error(err or "failed to switch to parent session")
                return
            end
            local parent = M.get()
            if not parent or not parent.rpc:is_running() then
                Notify.error("parent session not running")
                return
            end
            new_session_with_confirm(parent)
        end, { for_new_session = true })
        return
    end

    new_session_with_confirm(session)
end

--- Strip the fixed self-paced loop instruction suffix from a replayed user
--- message. Cheap substring guard first; lazy pcall require keeps the marker
--- module off the startup path.
---@param text string
---@return string text
---@return boolean self_paced
local function strip_loop_instruction_suffix(text)
    if type(text) ~= "string" or text == "" or not text:find("<!-- pi-loop-instruction", 1, true) then
        return text, false
    end
    local ok, marker = pcall(require, "pi.loop_marker")
    if not ok or type(marker) ~= "table" or type(marker.strip_instruction) ~= "function" then
        return text, false
    end
    local clean, stripped = marker.strip_instruction(text)
    if stripped then
        return clean, true
    end
    return text, false
end

--- Replay messages from get_messages response into chat.
---@param session pi.Session
---@param messages table[]
---@param opts? { live_tail?: boolean } `live_tail = true` (live view rebuild only): when the
---        replayed transcript ends on an unfinished tool call, revive that tail run as the live open
---        run so its spinner, activity row and elapsed clock survive the rebuild. Historical replay
---        (resume from disk, detached preview) leaves this nil/false and stays static.
local function replay_messages(session, messages, opts)
    session.chat:set_replaying(true)
    local pending_agent_end = false
    local tool_call_args = {} ---@type table<string, table>
    --- Timestamp of the latest replayed compaction (its summary message).
    ---@type number?
    local latest_compaction_ts = nil
    --- Timestamp of the latest assistant usage that actually wrote the context
    --- reading. Compared against the compaction to decide whether the number is
    --- still the pre-compaction occupancy (see the note before `set_replaying`).
    ---@type number?
    local last_usage_ts = nil
    for _, msg in ipairs(messages) do
        local role = msg.role
        -- Flush pending agent_end before a user message
        if pending_agent_end and role == "user" then
            session.chat:on_agent_end()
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
            local self_paced
            text, self_paced = strip_loop_instruction_suffix(text)
            local loop_meta = self_paced and { self_paced = true } or nil
            local parsed = require("pi.vision").parse(text)
            if parsed.model then
                -- Vision-transformed message: original text + description block.
                if parsed.text ~= "" then
                    session.chat:add_user_message(parsed.text, msg.timestamp, nil, nil, loop_meta)
                end
                session.chat:add_vision_block(parsed.model, parsed.description or "")
            elseif text ~= "" or image_count > 0 then
                session.chat:add_user_message(
                    text,
                    msg.timestamp,
                    image_count > 0 and image_count or nil,
                    nil,
                    loop_meta
                )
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
                        tool_calls[#tool_calls + 1] = {
                            id = part.toolCallId or part.id or "",
                            name = part.toolName or part.name or "tool",
                            args = normalize_tool_args(part.arguments or part.args or part.input),
                        }
                    end
                end
            end
            -- Replay thinking as a single block (session files store at most
            -- one thinking part per assistant message).
            local thinking_text = table.concat(thinking_parts, "\n")
            -- Replay carries the persisted message timing so grouped rendering can
            -- place blocks on the original timeline; `replay = true` marks these
            -- events as reconstructed rather than live (no spinner/duration ticking).
            local started_at = tonumber(msg.timestamp)
            local ended_at = (started_at and type(msg.durationMs) == "number") and (started_at + msg.durationMs) or nil
            if text ~= "" or #tool_calls > 0 or thinking_text ~= "" then
                -- Suppress agent header for tool-only continuation turns:
                -- if previous turn was tool-only and this turn is also tool-only,
                -- skip the header to keep consecutive tool calls visually grouped.
                -- A turn with thinking is NOT tool-only — the thinking block
                -- needs the agent header above it.
                local tool_only = text == "" and #tool_calls > 0 and thinking_text == ""
                if not (tool_only and pending_agent_end) then
                    if pending_agent_end then
                        -- Mid-turn replay boundary: live fires agent_end only once
                        -- per prompt, so suppress the seal here (the real end comes
                        -- at the true turn boundary or the final flush).
                        session.chat:on_agent_end(nil, { seal_run = false })
                        pending_agent_end = false
                    end
                    session.chat:on_agent_start(msg.timestamp)
                end
                if thinking_text ~= "" then
                    -- Replayed blocks keep their replay timing flags so the history
                    -- renders them unmeasured but anchored at the message's start/end.
                    session.chat:on_thinking_start({
                        unmeasured = true,
                        replay = true,
                        started_at = started_at,
                        ended_at = ended_at,
                    })
                    session.chat:on_thinking_delta(thinking_text)
                    session.chat:on_thinking_end()
                end
                if text ~= "" then
                    session.chat:on_text_delta(text)
                end
                -- Don't call on_agent_end yet — tool results follow as separate messages.
                -- Store pending tool calls so on_tool_end can fire before on_agent_end.
                for _, tc in ipairs(tool_calls) do
                    -- Replay passes the assistant message's start so the tool block
                    -- can be ordered against the replayed timeline like live.
                    session.chat:on_tool_start(tc.name, tc.id, tc.args, { replay = true, started_at = started_at })
                    if tc.args then
                        tool_call_args[tc.id] = tc.args
                    end
                end
                if #tool_calls == 0 then
                    session.chat:on_agent_end()
                else
                    pending_agent_end = true
                end
            end
            local stop = msg.stopReason
            if stop ~= "aborted" and stop ~= "error" and type(msg.usage) == "table" then
                session.chat:add_usage(msg.usage)
                if (msg.usage.input or 0) > 0 then
                    last_usage_ts = tonumber(msg.timestamp)
                end
            end
        elseif role == "toolResult" then
            local tool_call_id = msg.toolCallId or msg.toolUseId or ""
            local tool_name = msg.toolName or "tool"
            local is_error = msg.isError == true
            -- msg itself has .content, matching what on_tool_end expects as result.
            -- Replay passes the toolResult timestamp as the completion time.
            session.chat:on_tool_end(tool_name, tool_call_id, msg, is_error, {
                replay = true,
                ended_at = tonumber(msg.timestamp),
            })
            update_todo_mirror(session, tool_name, msg)
            -- Track files changed by edit/write tools during replay.
            local tc_args = not is_error and tool_call_args[tool_call_id]
            if tc_args then
                track_changed_file(session, tc_args)
            end
        elseif role == "compactionSummary" then
            if pending_agent_end then
                session.chat:on_agent_end()
                pending_agent_end = false
            end
            -- A replay only carries the summary text and the occupancy, so the
            -- matching record is found by both (the newest one wins). Passing
            -- it lets the history block render the numbers the live compaction
            -- reported; an unmatched replay renders as before.
            local summary = msg.summary or ""
            local tokens_before = tonumber(msg.tokensBefore) or 0
            -- A summary without a timestamp cannot be ordered against the
            -- usage it must invalidate; `math.huge` says "no usage is newer",
            -- which degrades to an unknown context instead of a stale number.
            latest_compaction_ts = tonumber(msg.timestamp) or math.huge
            session.chat:append_compaction_summary(
                summary,
                tokens_before,
                CompactionState.match(compaction_state(session), summary, tokens_before)
            )
        elseif role == "bashExecution" then
            if pending_agent_end then
                session.chat:on_agent_end()
                pending_agent_end = false
            end
            session.chat:on_bash_replay(msg)
        elseif role == "custom" then
            -- Extension lifecycle entries (the bg-tasks extension's
            -- pi2_bg_task messages) never render as conversation content, but
            -- they carry two things: the task table, which is folded in
            -- transcript order so a tool block replayed from here —
            -- wait_task's body leads with the command the task runs — resolves
            -- the command instead of a bare id (folding in order also means
            -- the terminal entries that follow a `started` one land on the same
            -- record, exactly as in the live path, and pending_agent_end is
            -- left alone: a custom entry is not a conversation turn), and a
            -- delivery report, whose one dim UI-only line is rendered from the
            -- same content the resumed model sees. Every caller starts from a
            -- cleared buffer, so the lines are drawn once per report.
            fold_bg_task_record(msg, session.id, session.attached_tab or session.tab)
            render_bg_task_note(msg, session.chat)
            if msg.customType == "pi2_goal_turn" then
                call_goal_hook("on_turn_message", session, msg)
            end
        end
    end
    -- Flush any remaining pending agent_end
    if pending_agent_end then
        session.chat:on_agent_end()
    end
    -- A live view rebuild replayed a transcript captured mid-tool: the backend
    -- is still executing that call, so revive the tail run instead of leaving it
    -- sealed and static. Only `live_tail` callers (M.reattach_view) opt in. The
    -- revive is queued behind the replay's own scheduled render callbacks (the
    -- seal included), so the run exists and is sealed by the time it runs.
    if opts and opts.live_tail and session.chat then
        local chat = session.chat
        vim.schedule(function()
            if chat and session.chat == chat then
                chat:revive_inflight_run()
            end
        end)
    end
    -- The usage of an assistant message describes the prompt it answered, so
    -- after a compaction the retained tail's last usage is the PRE-compaction
    -- occupancy: the number the compaction just freed. pi applies the same rule
    -- (`getContextUsage` trusts usage only from a response after the latest
    -- compaction) and reports an unknown context until the next response; the
    -- statusline renders it as `?/200k`. A later assistant message — live or
    -- part of a newer replay — restores the reading.
    if latest_compaction_ts ~= nil and (last_usage_ts == nil or last_usage_ts <= latest_compaction_ts) then
        session.chat:clear_context()
    end
    session.chat:set_replaying(false)
end

---@param session pi.Session
---@param result table compaction result (`compaction_end`'s `result`)
---@param will_retry boolean
rebuild_after_compaction = function(session, result, will_retry)
    session._compaction_rebuilding = true
    session._compaction_event_queue = {}
    if will_retry and session.chat then
        session.chat:flush_compaction_queue(true)
    end

    local sent = session.rpc:send({ type = "get_messages" }, function(res)
        vim.schedule(function()
            if not session.chat then
                finish_compaction_rebuild(session, not will_retry, will_retry)
                return
            end
            if not res.success then
                local err = res.error or "Failed to load compacted session messages"
                Notify.error(err)
                session.chat:on_error(err, { pad_top = true, pad_bottom = true })
                finish_compaction_rebuild(session, not will_retry, will_retry)
                return
            end

            local messages = (res.data or {}).messages or {}
            session.changed_files = {}
            session._pending_file_change_args = nil
            session.chat:clear_for_compaction_rebuild()
            call_goal_hook("on_history_cleared", session)
            show_startup_block(session, CommandsCache.list())
            replay_messages(session, messages)
            session.chat:add_notice(compaction_finished_text(result))
            M.refresh_state(session)
            vim.schedule(function()
                finish_compaction_rebuild(session, not will_retry, will_retry)
            end)
        end)
    end)
    if not sent then
        finish_compaction_rebuild(session, false)
    end
end

--- Reload the current session's messages into the chat: clear -> get_messages
--- -> replay. Used after in-place session-tree navigation (:PiTree), where the
--- backend moved the leaf and the active branch's context changed.
---@param session pi.Session
function M.reload_messages(session)
    -- A reload replaces the active conversation (fork / clone / tree branch):
    -- timed loops belong to the old conversation epoch, so drop them and never
    -- restore an old record over the reloaded transcript.
    local old_keys = capture_loop_keys(session)
    session._loop_restore_done = true
    discard_loop_state(session, old_keys or {})
    vim.schedule(function()
        session.changed_files = {}
        session._pending_file_change_args = nil
        session.chat:clear()
        call_goal_hook("on_history_cleared", session)
        -- A branch switch (`:PiTree` / fork / clone / `--fork`) replaced the
        -- conversation: clear a stale goal mirror unless a digest for the new
        -- conversation already arrived at/after the bumped epoch.
        call_goal_hook("on_conversation_replaced", session)
        session.chat:show_loading()
    end)

    local sent = session.rpc:send({ type = "get_messages" }, function(res)
        vim.schedule(function()
            session.chat:clear_placeholder()
            if not res.success then
                local err = res.error or "Failed to load session messages"
                Notify.error(err)
                session.chat:on_error(err, { pad_top = true, pad_bottom = true })
                session.chat:ensure_shown_and_focus_prompt()
                return
            end

            local messages = (res.data or {}).messages or {}
            -- Fetch commands, show startup block, then replay.
            CommandsCache.fetch(session.rpc, function(commands)
                show_startup_block(session, commands)
                replay_messages(session, messages)
                M.refresh_state(session)
                session.chat:ensure_shown_and_focus_prompt()
            end)
        end)
    end)
    if not sent then
        vim.schedule(function()
            session.chat:clear()
            Notify.error("Failed to load session messages")
            session.chat:on_error("Failed to load session messages", { pad_top = true, pad_bottom = true })
            session.chat:ensure_shown_and_focus_prompt()
        end)
    end
end

--- Rebind the tab UI to a live session without `switch_session` (which would abort
--- the agent). Mirrors compaction rebuild: queue inbound events, get_messages,
--- clear + replay, flush the queue, restore busy/compacting status.
---@param session pi.Session
---@param callback? fun(ok: boolean)
---@param opts? { focus?: boolean } Focus the prompt after rebuilding (default true). Set false for background tabs.
function M.reattach_view(session, callback, opts)
    local focus = not (opts and opts.focus == false)
    ---@param ok boolean
    local function done(ok)
        if callback then
            vim.schedule(function()
                callback(ok)
            end)
        end
    end

    session._view_rebuilding = true
    session._view_event_queue = session._view_event_queue or {}

    local chat = session.chat
    if not chat then
        finish_view_rebuild(session)
        done(true)
        return
    end

    session.changed_files = {}
    session._pending_file_change_args = nil
    chat:clear()
    call_goal_hook("on_history_cleared", session)
    chat:show_loading()

    local sent = session.rpc:send({ type = "get_messages" }, function(res)
        vim.schedule(function()
            if not session._view_rebuilding then
                done(false)
                return
            end
            local bound = session.chat
            if not bound then
                finish_view_rebuild(session)
                done(false)
                return
            end
            bound:clear_placeholder()
            if not res.success then
                local err = res.error or "Failed to load session messages"
                Notify.error(err)
                bound:on_error(err, { pad_top = true, pad_bottom = true })
                finish_view_rebuild(session)
                bound:ensure_shown_and_focus_prompt({ focus = focus })
                done(false)
                return
            end

            local messages = (res.data or {}).messages or {}
            show_startup_block(session, CommandsCache.list())
            replay_messages(session, messages, { live_tail = session._detached_busy == true })
            M.refresh_state(session)
            vim.schedule(function()
                finish_view_rebuild(session)
                maybe_restore_loop_state(session)
                if session.chat then
                    session.chat:ensure_shown_and_focus_prompt({ focus = focus })
                end
                done(true)
            end)
        end)
    end)
    if not sent then
        finish_view_rebuild(session)
        Notify.error("Failed to load session messages")
        if session.chat then
            session.chat:on_error("Failed to load session messages", { pad_top = true, pad_bottom = true })
            session.chat:ensure_shown_and_focus_prompt({ focus = focus })
        end
        done(false)
    end
end

--- Load a session by path: switch_session -> clear chat -> get_messages -> replay.
---@param session pi.Session
---@param session_path string
---@param opts? pi.LoadSessionOpts
---@param callback? fun(ok: boolean) Invoked after switch_session succeeds or fails.
function load_session(session, session_path, opts, callback)
    opts = opts or {}
    local focus = opts.focus ~= false
    -- Capture the old conversation's loop keys before `session_file`/id/cwd
    -- are overwritten by the target below.
    local old_keys = capture_loop_keys(session)
    local target_file_key = loop_file_key(session_path)
    local rebind_context = opts.rebind_parent_context ~= false
    session._loop_replay_pending = true
    Attention.begin_session_transition(session)
    -- Bump the goal replacement watermark before switch_session can emit the
    -- resumed conversation's session_start digest.
    call_goal_hook("on_conversation_started", session)

    local function done(ok)
        if callback then
            vim.schedule(function()
                callback(ok)
            end)
        end
    end

    local sent_switch = session.rpc:send({ type = "switch_session", sessionPath = session_path }, function(msg)
        local data = msg.data or {}
        if not msg.success then
            session._loop_replay_pending = nil
            vim.schedule(function()
                Attention.end_session_transition(session, false)
                Notify.error(msg.error or "Failed to switch session")
            end)
            done(false)
            return
        end
        if data.cancelled then
            session._loop_replay_pending = nil
            vim.schedule(function()
                Attention.end_session_transition(session, false)
                Notify.warn("Session switch was cancelled")
            end)
            done(false)
            return
        end

        Attention.end_session_transition(session, true)
        if rebind_context then
            session._loop_restore_done = nil
            if target_file_key and old_keys and old_keys.file == target_file_key then
                -- Same-file reopen: flush the in-memory loops to the record and
                -- clear memory, but never discard the target record. `Loop.discard`
                -- would collect both the session's current key and the state's
                -- `owner_key` (the target file key) and delete it.
                suspend_loop_state(session)
            else
                -- A resume replaces the conversation file in place: drop the old
                -- epoch's loops and saved record BEFORE any identity mutation so
                -- the loop core cannot derive the target conversation's new keys.
                local discard_keys = loop_key_list(old_keys)
                if target_file_key then
                    local filtered = {}
                    for _, key in ipairs(discard_keys) do
                        if key ~= target_file_key then
                            filtered[#filtered + 1] = key
                        end
                    end
                    discard_keys = filtered
                end
                discard_loop_state(session, discard_keys)
            end
        else
            -- View switches (rebind_parent_context = false) keep the viewed
            -- session's in-memory loops; only restore if none exist.
            session._loop_restore_done = nil
        end
        session.session_file = session_path
        -- A resumed session anchors to the cwd its process actually runs in
        -- (explicit worktree/sub-session cwd), falling back to the cwd recorded
        -- in the session file only when no process cwd is fixed. Nonexistent
        -- directories are never adopted (a moved/recreated checkout can leave
        -- the header pointing at a ghost path).
        local target_cwd = resumed_session_cwd(session, session_path)
        if type(target_cwd) == "string" and target_cwd ~= session.cwd then
            session.cwd = target_cwd
            vim.schedule(function()
                if session.chat then
                    session.chat:set_cwd(target_cwd)
                end
            end)
        end
        -- The loaded file does not carry worktree metadata; re-detect it from
        -- the resolved cwd so release/Ship keep finding their target. An
        -- assigned worktree is the parent's, not this session's: never turn it
        -- into an owned one (that would make close release someone else's
        -- checkout).
        if type(session.assigned_worktree) ~= "table" then
            rebind_resumed_worktree(session, session.cwd)
        end
        bind_session_worktree(session)
        if opts.rebind_parent_context ~= false then
            require("pi.subsessions").on_parent_resumed(session, session_path)
        end
        require("pi.ui.sessions").invalidate(session)
        require("pi.ui.sessions").clear_flags(session)
        require("pi.ui.sessions").request_refresh()
        reset_todo_state(session)
        -- The resumed conversation's goal is rehydrated from the backend
        -- extension's session_start digest (which lands via entry_appended).
        -- The watermark keeps a digest that arrived before this response and
        -- clears the old conversation's mirror when no digest ever comes.
        call_goal_hook("on_conversation_replaced", session)
        -- The resumed session's model was restored from its session file by
        -- core; adopt it as this tab's pin.
        refresh_state_and_pin(session)
        done(true)

        -- Revive (and other headless loads) switch the file before the chat is
        -- bound; the caller rebuilds via reattach_view. Sending get_messages
        -- here would race that rebuild once bind_chat lands.
        if not session.chat then
            session._loop_replay_pending = nil
            return
        end

        vim.schedule(function()
            if not session.chat then
                return
            end
            session.changed_files = {}
            session._pending_file_change_args = nil
            session.chat:clear()
            call_goal_hook("on_history_cleared", session)
            session.chat:show_loading()
        end)

        local sent_messages = session.rpc:send({ type = "get_messages" }, function(res)
            vim.schedule(function()
                if not session.chat then
                    session._loop_replay_pending = nil
                    return
                end
                session.chat:clear_placeholder()
                if not res.success then
                    session._loop_replay_pending = nil
                    local err = res.error or "Failed to load session messages"
                    Notify.error(err)
                    session.chat:on_error(err, { pad_top = true, pad_bottom = true })
                    session.chat:ensure_shown_and_focus_prompt({ focus = focus })
                    return
                end

                local messages = (res.data or {}).messages or {}
                -- Fetch commands, show startup block, then replay.
                CommandsCache.fetch(session.rpc, function(commands)
                    show_startup_block(session, commands)
                    replay_messages(session, messages)
                    session.chat:ensure_shown_and_focus_prompt({ focus = focus })
                    session._loop_replay_pending = nil
                    maybe_restore_loop_state(session)
                end)
            end)
        end)
        if not sent_messages then
            vim.schedule(function()
                if not session.chat then
                    session._loop_replay_pending = nil
                    return
                end
                session._loop_replay_pending = nil
                session.chat:clear()
                Notify.error("Failed to load session messages")
                session.chat:on_error("Failed to load session messages", { pad_top = true, pad_bottom = true })
                session.chat:ensure_shown_and_focus_prompt({ focus = focus })
            end)
        end
    end)

    if not sent_switch then
        session._loop_replay_pending = nil
        Attention.end_session_transition(session, false)
        done(false)
    end
end

---@class pi.ResumeSessionInfo : pi.SessionInfo
---@field worktree? string Managed worktree name this session runs in.
---@field worktree_info? table Worktree metadata (`pi.WorktreeInfo`) for that checkout.

---@class pi.SessionSelectItem
---@field session pi.ResumeSessionInfo
---@field file string
---@field worktree? table Managed worktree the session runs in (resume target).
---@field worktree_info? table Alias for `worktree` — the resume layout reads either spelling.

---@class pi.ResumePendingEntry
---@field path string Transcript file whose metadata still needs filling.
---@field session pi.ResumeSessionInfo Live session table inside the picker items.
---@field dir string Sessions directory used to resolve `path` in `HistoryCache`.

---@class pi.ResumePickerHooks
---@field refresh? fun() Re-render the open picker after background metadata updates.

--- Two worktree info tables describe the same checkout (identity or path).
---@param a any
---@param b any
---@return boolean
local function same_worktree(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then
        return false
    end
    if a == b then
        return true
    end
    return same_path(a.path, b.path)
end

--- Resume context for a picker item (nil = historical in-place resume).
---
--- The recorded cwd is used for **every** session, not only worktree rows: a
--- worktree → main resume (or any plain session recorded in another directory)
--- must restart the process in that cwd instead of resuming the transcript in
--- the directory the old process happens to run in.
---@param item pi.SessionSelectItem
---@return pi.ResumeTarget?
local function resume_target_for(item)
    local worktree = type(item.worktree) == "table" and item.worktree or nil
    local cwd = worktree and type(worktree.path) == "string" and worktree.path or nil
    if type(cwd) ~= "string" or cwd == "" then
        cwd = item.session.cwd
    end
    if type(cwd) ~= "string" or cwd == "" then
        return nil
    end
    return { cwd = cwd, worktree = worktree, session_id = item.session.id }
end

--- Shared renderer for resume-picker rows: date + display name or first message.
--- Which checkout a session belongs to is the picker's group title, never a
--- per-row suffix (`pi.sessions.resume_layout` renders both backends).
---@param session pi.ResumeSessionInfo
---@return string
local function format_resume_item(session)
    return ResumeLayout.format_session(session)
end

--- Find a live session in another tab backed by the given session file.
--- Paths stay unknown until the backend's first get_state response, so a
--- freshly spawned process may not match yet — the guard is a safety net
--- against the common "resume what's running over there" case, not a ledger.
---@param session_path string
---@param exclude_tab pi.TabId? Tab whose own live copy never counts as a conflict (the reopen target).
---@return pi.Session?
local function find_live_elsewhere(session_path, exclude_tab)
    for _, s in pairs(registry) do
        if s.attached_tab ~= exclude_tab and s.rpc:is_running() and s.session_file == session_path then
            return s
        end
    end
    return nil
end

--- Is an LLM run in flight on this session — as opposed to "the process is
--- still alive"? A run spans `agent_start`..`agent_settled`, so tool execution
--- and a turn blocked on an attention request are active too, and the two states
--- that live around an agent turn (compaction, the auto-retry backoff) count as
--- well. `session._detached_busy` is the session-level flag and survives a view
--- rebuild, where the chat's own streaming flag is briefly false.
---
--- The chat methods are probed instead of assumed: orchestration specs drive
--- resume paths with partial fake chats (the same contract
--- `capture_detached_run_state` keeps).
---@param session pi.Session
---@return boolean active
---@return string? what "working"|"compacting"|"retrying"
function M.is_run_in_flight(session)
    if type(session) ~= "table" then
        return false, nil
    end
    local chat = session.chat
    if chat then
        if type(chat.is_compacting) == "function" then
            if chat:is_compacting() then
                return true, "compacting"
            end
        elseif session._detached_compacting then
            return true, "compacting"
        end
        if type(chat.is_retrying) == "function" then
            if chat:is_retrying() then
                return true, "retrying"
            end
        elseif session._detached_retrying then
            return true, "retrying"
        end
        if type(chat.is_streaming) == "function" then
            if chat:is_streaming() then
                return true, "working"
            end
        end
    else
        if session._detached_compacting then
            return true, "compacting"
        end
        if session._detached_retrying then
            return true, "retrying"
        end
    end
    if session._detached_busy then
        return true, "working"
    end
    return false, nil
end

-- Defined below: the destructive half of a resume, reached only once the
-- guard above it has nothing left to ask.
---@type fun(session_path: string, opts: pi.SessionCreateOpts?, new_tab: boolean?, resume: pi.ResumeTarget?)
local do_open_resume_target

--- Open a past session picked from :PiResume, asking first when this tab's
--- session is mid-run.
---
--- Replacing a live conversation here is destructive and irreversible: an
--- in-place resume sends `switch_session` to this tab's own process and pi
--- aborts the running agent before switching, while a resume into another
--- directory stops the process outright. Neither is something to discover
--- afterwards, so a run in flight turns the open into a confirmation. Opening in
--- a new tab leaves this tab's session alone and never asks (the guard below
--- only covers the replacing form).
---
--- The confirmation deliberately precedes `prepare_resume_target`: a resume
--- that is about to be cancelled must not recover a deleted checkout first, and
--- the target cwd is known synchronously either way.
---@param session_path string
---@param opts? pi.SessionCreateOpts
---@param new_tab? boolean
---@param resume? pi.ResumeTarget
local function open_resume_target(session_path, opts, new_tab, resume)
    local current = not new_tab and M.get() or nil
    if not current or not current.rpc:is_running() then
        do_open_resume_target(session_path, opts, new_tab, resume)
        return
    end
    local active, what = M.is_run_in_flight(current)
    if not active then
        do_open_resume_target(session_path, opts, new_tab, resume)
        return
    end

    local target_cwd = resume and resume.cwd or nil
    local cross = type(target_cwd) == "string"
        and target_cwd ~= ""
        and not same_path(current._process_cwd or current.cwd, target_cwd)
    local activity = ({ compacting = "compacting its context", retrying = "retrying its last turn" })[what]
        or "still working"
    local consequence
    if cross then
        consequence = (
            "Resuming opens a session recorded in %s: the process restarts there and this tab's run"
            .. " stops (its transcript stays on disk)."
        ):format(target_cwd)
    else
        consequence = "Resuming replaces it here and cancels the running turn."
    end
    local message = ("The session in this tab is %s. %s"):format(activity, consequence)
        .. " To keep the run, reopen the picker with <C-t> (new tab)."
    Dialog.confirm({
        title = "Resume into a running session?",
        message = message,
    }, function(confirmed)
        if confirmed then
            do_open_resume_target(session_path, opts, new_tab, resume)
        end
    end)
end

--- Open a past session picked from :PiResume: optionally move to a fresh
--- tabpage first, restart the process when the target cwd differs from the
--- running one, then switch to `session_path`.
---
--- A backend process cannot change cwd mid-flight, so resuming a session that
--- belongs to another directory (typically a managed worktree, opened from the
--- main checkout) closes the current process and starts a new one in the target
--- cwd before the session file is switched. That keeps the process cwd and the
--- UI anchor (`session.cwd`) identical instead of running the new transcript
--- from the old directory.
---
--- If the conversation is still live in another tab, a confirm dialog guards
--- against spawning a second backend process writing the same session file
--- (the two copies would diverge).
---@param session_path string
---@param opts? pi.SessionCreateOpts
---@param new_tab? boolean
---@param resume? pi.ResumeTarget Managed-worktree target (cwd + metadata).
function do_open_resume_target(session_path, opts, new_tab, resume)
    ---@param target pi.ResumeTarget?
    local function start(target)
        if new_tab then
            vim.cmd("tabnew")
        end
        local target_cwd = target and target.cwd or nil
        local target_worktree = target and target.worktree or nil
        local current = M.get()
        if current and type(target_cwd) == "string" and target_cwd ~= "" then
            local process_cwd = current._process_cwd or current.cwd
            if not same_path(process_cwd, target_cwd) then
                -- A run still in flight here was already confirmed by
                -- `open_resume_target`; stopping the process is the point of
                -- the cross-directory resume, not an accident.
                -- Stop first: the new process must start in the target cwd so
                -- `session.cwd` and the backend's cwd never diverge.
                M.close_session(current)
                current = M.get()
            end
        end

        local session = current
        if not session then
            local create_opts = opts
            if type(target_cwd) == "string" and target_cwd ~= "" then
                create_opts = {
                    cwd = target_cwd,
                    worktree = target_worktree,
                    layout = opts and opts.layout or nil,
                }
            end
            session = M.get_or_create(create_opts)
        end
        if not session then
            return
        end
        if type(target_worktree) == "table" and not same_worktree(session.worktree, target_worktree) then
            -- Adopt the checkout metadata before the switch, so release/Ship
            -- see it immediately after the resume.
            session.worktree = target_worktree
        end
        if new_tab then
            -- A resume opened in a new tab joins its checkout's block in the
            -- tabline; an in-place resume keeps the current tab where it is.
            require("pi.sessions.tab_order").place_for(session)
        end
        session.chat:show({ loading = true })
        load_session(session, session_path)
    end

    ---@param target pi.ResumeTarget?
    local function proceed(target)
        -- For an in-place open the destination is the current tab: reopening
        -- this tab's own live copy is the normal self-switch, so exclude it from
        -- the conflict check. A new-tab open conflicts with any live copy.
        local live = find_live_elsewhere(session_path, new_tab and nil or current_tab())
        if not live then
            start(target)
            return
        end
        Dialog.confirm({
            title = "Session already open",
            message = "This conversation is still running in another tab. Opening it again spawns a second"
                .. " process writing the same session file (they will diverge). Continue?",
        }, function(confirmed)
            if confirmed then
                start(target)
            end
        end)
    end

    if resume and (resume.cwd or resume.worktree) then
        -- Recover a removed worktree (legacy integration record / snapshot) before
        -- touching any process. On failure this reports why and opens nothing -
        -- it never falls back to the main checkout.
        require("pi.worktree_session").prepare_resume_target(resume, function(target)
            vim.schedule(function()
                if not target then
                    return
                end
                proceed(target)
            end)
        end)
        return
    end
    proceed(nil)
end

--- Picker context shared by both backends: the main checkout's group title and
--- the checkout the caller currently runs in (which the layout puts first).
---
--- `Worktree.detect` is pure filesystem work (and cached), so naming the main
--- partition and locating the current checkout spawns no git subprocess;
--- anything unexpected falls back to the directory's basename, and the anchor
--- keeps working (just without a repository root) when detection fails.
---@class pi.ResumeContext
---@field repo_name string Title of the main-checkout partition
---@field current pi.ResumeAnchor Checkout the current session runs in

--- The current session's workspace is the anchor, because a worktree session
--- runs in its checkout while Neovim's cwd stays wherever it was started;
--- without a session the editor's cwd is all there is.
---@return pi.ResumeContext
local function resume_context()
    local session = M.get()
    local cwd = session and type(session.cwd) == "string" and session.cwd ~= "" and session.cwd or vim.fn.getcwd()
    local repo_root = nil
    local ok, Worktree = pcall(require, "pi.worktree")
    if ok and type(Worktree) == "table" and type(Worktree.detect) == "function" then
        local detected, info = pcall(Worktree.detect, cwd)
        if detected and type(info) == "table" and type(info.repo_root) == "string" and info.repo_root ~= "" then
            repo_root = info.repo_root
        end
    end
    return {
        repo_name = vim.fs.basename(repo_root or cwd),
        current = { cwd = cwd, repo_root = repo_root },
    }
end

--- Picker rows for the collected items: one partition per checkout, optionally
--- narrowed by the prompt. `pi.sessions.resume_layout` owns every decision.
---@param items pi.SessionSelectItem[]
---@param query? string
---@param context? pi.ResumeContext
---@return pi.ResumeRow[]
local function resume_rows(items, query, context)
    context = context or resume_context()
    ---@type pi.ResumeRow[]
    local rows = ResumeLayout.rows(items, {
        query = query,
        repo_name = context.repo_name,
        current = context.current,
    })
    return rows
end

--- Order-preserving telescope sorter: rows already arrive filtered and ordered
--- from `pi.sessions.resume_layout`, so telescope must not re-score them.
---
--- Telescope versions differ: `config.values.empty_sorter` only exists in newer
--- builds (the installed ones expose `telescope.sorters.empty()` instead), so
--- resolve the first API that exists. A re-scoring fallback still beats a
--- picker that throws on a missing field. Exposed as a test hook so the
--- resolution is checked against the real plugin, not only a stub.
---@return table? sorter
function M._resume_sorter()
    local ok_conf, conf = pcall(require, "telescope.config")
    ---@type table?
    local values = nil
    if ok_conf and type(conf) == "table" and type(conf.values) == "table" then
        values = conf.values
    end
    if values and type(values.empty_sorter) == "function" then
        return values.empty_sorter()
    end
    local ok_sorters, sorters = pcall(require, "telescope.sorters")
    if ok_sorters and type(sorters) == "table" and type(sorters.empty) == "function" then
        return sorters.empty()
    end
    if values and type(values.generic_sorter) == "function" then
        return values.generic_sorter()
    end
    return nil
end

-- Defined below; the pickers reopen themselves from group rows and after a
-- deletion, so the two backend functions need it in scope.
---@type fun(items: pi.SessionSelectItem[], opts?: pi.SessionCreateOpts, hooks?: pi.ResumePickerHooks)
local show_resume_picker

--- Open the resume list through a dedicated telescope picker.
--- Returns false when telescope is unavailable so the caller falls back to
--- the generic vim.ui.select flow below.
---
--- Rows and ordering come from `pi.sessions.resume_layout`, so the finder is
--- dynamic (recomputed per prompt) and the sorter is empty: filtering and
--- ordering already happened, telescope only paints.
---
--- Keybindings (hinted in the picker title): <CR>/o open in the current tab,
--- t/<C-t> open in a new tab, <C-x> delete the selected session(s). Group title
--- rows are not sessions: the keys step to the next session row.
---@param items pi.SessionSelectItem[]
---@param opts? pi.SessionCreateOpts
---@param hooks? pi.ResumePickerHooks
---@return boolean handled
local function open_with_telescope(items, opts, hooks)
    local ok_telescope = pcall(require, "telescope")
    if not ok_telescope then
        return false
    end

    local themes = require("telescope.themes")
    local pickers = require("telescope.pickers")
    local finders = require("telescope.finders")
    local actions = require("telescope.actions")
    local action_state = require("telescope.actions.state")

    local context = resume_context()
    --- Rows behind the current prompt; a group row is only a title, so the
    --- selection helpers walk this list to find the next session row.
    ---@type pi.ResumeRow[]
    local current_rows = {}

    ---@param row pi.ResumeRow
    ---@return table telescope entry
    local function entry_maker(row)
        local entry = { value = row, ordinal = row.text }
        if row.kind == "group" then
            -- Title row: painted like the :PiSessions worktree header (and
            -- non-resumable, see below). `display` must return the text plus a
            -- list of `{ {start, end}, hl_group }` blocks — telescope passes the
            -- second value straight to `hi_display`, which iterates it.
            entry.display = function(e)
                local text = e.value.text
                return text, { { { 0, #text }, "PiSessionsListWorktree" } }
            end
        else
            entry.display = row.text
        end
        return entry
    end

    ---@param prompt string
    ---@return pi.ResumeRow[]
    local function rows_for(prompt)
        current_rows = resume_rows(items, prompt, context)
        return current_rows
    end

    --- Session behind the selection; a group title resolves to the next session
    --- row (wrapping around), so every open key acts on a resumable row.
    ---@param prompt_bufnr integer
    ---@return pi.SessionSelectItem?
    local function selected_item(prompt_bufnr)
        local selection = action_state.get_selected_entry(prompt_bufnr)
        if not selection or type(selection.value) ~= "table" then
            return nil
        end
        if selection.value.kind == "session" then
            return selection.value.item
        end
        local count = #current_rows
        if count == 0 then
            return nil
        end
        -- `entry.index` is the 1-based position in the rows the finder shows.
        local index = tonumber(selection.index) or 0
        for offset = 1, count do
            local row = current_rows[((index + offset - 1) % count) + 1]
            if row.kind == "session" then
                return row.item
            end
        end
        return nil
    end

    -- NOTE: pickers.new(opts, defaults) lets `opts` (this first table) win on
    -- key conflicts, and get_dropdown pins results_title = false. The titles
    -- must live in that same first table or the key hint gets clobbered.
    local picker = pickers.new(
        themes.get_dropdown({
            previewer = false,
            prompt_title = "Resume session",
            results_title = " <CR>/o open · t/<C-t> new tab · <C-x> delete ",
        }),
        {
            finder = finders.new_dynamic({ entry_maker = entry_maker, fn = rows_for }),
            sorter = M._resume_sorter(),
            attach_mappings = function(prompt_bufnr, map)
                local function open(new_tab)
                    local item = selected_item(prompt_bufnr)
                    if not item then
                        return
                    end
                    actions.close(prompt_bufnr)
                    vim.schedule(function()
                        open_resume_target(item.file, opts, new_tab, resume_target_for(item))
                    end)
                end

                actions.select_default:replace(function()
                    open(false)
                end)
                map("n", "o", function()
                    open(false)
                end)
                map("n", "t", function()
                    open(true)
                end)
                map("n", "<C-t>", function()
                    open(true)
                end)
                map("i", "<C-t>", function()
                    open(true)
                end)

                map({ "n", "i" }, "<C-x>", function()
                    ---@type pi.SessionSelectItem[]
                    local targets = {}
                    for _, entry in ipairs(action_state.get_multi_selection(prompt_bufnr)) do
                        local row = entry.value
                        if type(row) == "table" and row.kind == "session" then
                            targets[#targets + 1] = row.item
                        end
                    end
                    if #targets == 0 then
                        local item = selected_item(prompt_bufnr)
                        if item then
                            targets[1] = item
                        end
                    end
                    if #targets == 0 then
                        return
                    end
                    local msg = #targets == 1 and "Delete session?" or (("Delete %d sessions?"):format(#targets))
                    if vim.fn.confirm(msg, "&Yes\n&No", 2) ~= 1 then
                        return
                    end
                    ---@type table<string, boolean>
                    local deleted = {}
                    for _, target in ipairs(targets) do
                        deleted[target.file] = true
                        local ok, err = os.remove(target.file)
                        if not ok then
                            Notify.warn("Failed to delete session: " .. (err or target.file))
                        end
                    end
                    local remaining = {}
                    for _, item in ipairs(items) do
                        if not deleted[item.file] then
                            remaining[#remaining + 1] = item
                        end
                    end
                    items = remaining
                    if #remaining == 0 then
                        actions.close(prompt_bufnr)
                        Notify.info("No sessions remaining")
                        return
                    end
                    -- The dynamic finder re-runs `rows_for`, so a plain
                    -- refresh re-groups the surviving sessions.
                    action_state.get_current_picker(prompt_bufnr):refresh()
                end)
                return true
            end,
        }
    )
    local found = picker:find()
    if found ~= nil then
        picker = found
    end
    if type(hooks) == "table" then
        local refresh_scheduled = false
        hooks.refresh = function()
            if refresh_scheduled then
                return
            end
            refresh_scheduled = true
            vim.schedule(function()
                refresh_scheduled = false
                if type(picker) ~= "table" then
                    return
                end
                -- The picker may have been closed while the fill was running:
                -- `prompt_bufnr` is nil on fake pickers (specs) and a stale
                -- integer on a closed real one — refresh neither in the latter
                -- case nor without a refresh function.
                local prompt_bufnr = picker.prompt_bufnr
                if type(prompt_bufnr) == "number" and not vim.api.nvim_buf_is_valid(prompt_bufnr) then
                    return
                end
                pcall(picker.refresh, picker)
            end)
        end
    end
    return true
end

--- Predicate answering "is this session id somebody's sub-session?".
---
--- Child bookkeeping lives in the **parent's** workspace manifest, so a row's
--- parentage is only decidable against the workspace(s) it could belong to:
--- Neovim's cwd for a child spawned from the main checkout into a `sub-*`
--- worktree, the checkout itself when the parent ran there.
---
--- Each workspace's child-id set is preloaded once (not looked up per session)
--- from `pi.sessions.history_cache`, validated against the manifest's stat
--- fingerprint. A cache miss re-reads the manifest (invalidating its in-memory
--- cache first) and stores the set for the next resume.
---@param cwds string[] Workspaces whose manifests record the children
---@return fun(id: string?): boolean
local function child_session_check(cwds)
    local Manifest = require("pi.subsessions.manifest")
    local History = require("pi.sessions.history")
    local HistoryCache = require("pi.sessions.history_cache")
    ---@type table<string, boolean>[]
    local child_sets = {}
    for _, cwd in ipairs(cwds) do
        local ok, ids = pcall(function()
            local dir = History.get_sessions_dir(cwd)
            local manifest_path = Manifest.path(cwd)
            local stat = HistoryCache.stat(manifest_path)
            local cache = HistoryCache.load(dir)
            local cached = nil
            if stat and type(cache.get_children) == "function" then
                local ok_get, hit = pcall(cache.get_children, cache, manifest_path, stat)
                if ok_get then
                    cached = hit
                end
            end
            if cached ~= nil then
                return cached
            end
            if type(Manifest.invalidate) == "function" then
                pcall(Manifest.invalidate, cwd)
            end
            local manifest = Manifest.load(cwd)
            ---@type table<string, boolean>
            local set = {}
            if type(manifest) == "table" then
                for id, entry in pairs(manifest) do
                    if type(id) == "string" and id ~= "" and type(entry) == "table" and entry.parent_id ~= nil then
                        set[id] = true
                    end
                end
            end
            if stat then
                if type(cache.put_children) == "function" then
                    pcall(cache.put_children, cache, manifest_path, stat, set)
                end
                if type(cache.save) == "function" then
                    pcall(cache.save, cache)
                end
            end
            return set
        end)
        if ok and type(ids) == "table" then
            child_sets[#child_sets + 1] = ids
        end
    end
    return function(id)
        if type(id) ~= "string" or id == "" then
            return false
        end
        for _, set in ipairs(child_sets) do
            if set[id] then
                return true
            end
        end
        return false
    end
end

--- Drop sub-session transcripts: they are reopened through `:PiSubSwitch`, not
--- the resume picker.
---@param sessions pi.SessionInfo[]
---@param cwds string[] Workspaces whose manifests record the children
---@return pi.SessionInfo[]
local function filter_top_level_sessions(sessions, cwds)
    local is_child = child_session_check(cwds)
    ---@type pi.SessionInfo[]
    local out = {}
    for _, session in ipairs(sessions) do
        if not is_child(session.id) then
            out[#out + 1] = session
        end
    end
    return out
end

--- Collect resume entries: sessions of Neovim's cwd plus those of every linked
--- worktree of the same repository — git's own view, so a checkout created
--- outside pi (`git worktree add ../x`) is included too. Checkouts git still
--- reports as missing/prunable and checkouts deleted but recoverable from a
--- snapshot (`Worktree.snapshot_worktrees`) are enumerated as well; they only
--- surface in the picker when a resumable (top-level) session lives there.
---
--- Cross-worktree resume must not require `:cd` into the checkout: candidate
--- worktrees are enumerated through the git-side module and each checkout's
--- session directory is read through `History.list_fast(cwd)` (which is a pure
--- path encoding, so it also works for a directory that no longer exists). Rows
--- carry the worktree name for display and the info table so opening one can
--- start the process in that cwd — or recover the checkout first.
---
--- Falls back to the historical single-workspace list when there is nothing to
--- discover (no worktree module, no `list`/`snapshot_worktrees`, and neither the
--- repository's worktree root, a snapshot store, nor git's linked-worktree
--- registry) — plain sessions keep their exact old behaviour and ordering.
---
--- Listings use `History.list_fast`, so rows appear from header/cache metadata
--- immediately. Header-only entries that survive filtering are reported in
--- `pending` so the caller can fill them in the background (never a child
--- session: `filter_top_level_sessions` already dropped those).
---@class pi.ResumeRawListing
---@field sessions pi.SessionInfo[]
---@field pending_set table<string, boolean>

---@param callback fun(items: pi.ResumeSessionInfo[], pending: pi.ResumePendingEntry[])
local function collect_resume_sessions(callback)
    local History = require("pi.sessions.history")
    ---@type pi.ResumeSessionInfo[]
    local items = {}
    ---@type table<string, pi.ResumeSessionInfo>
    local by_path = {}
    ---@type pi.ResumePendingEntry[]
    local pending = {}
    ---@type table<string, boolean>
    local pending_added = {}
    local merged = false
    --- Raw listings memoized per sessions directory: Neovim running inside a
    --- linked worktree can see the same directory from the cwd listing and from
    --- `Worktree.list`, and must not list/read it twice.
    ---@type table<string, pi.ResumeRawListing>
    local listings = {}

    ---@param cwd? string
    ---@return pi.ResumeRawListing, string
    local function list_workspace(cwd)
        local dir = History.get_sessions_dir(cwd)
        local cached = listings[dir]
        if cached then
            return cached, dir
        end
        local sessions
        local pending_paths
        if type(History.list_fast) == "function" then
            sessions, pending_paths = History.list_fast(cwd)
        else
            sessions, pending_paths = History.list(cwd), {}
        end
        if type(sessions) ~= "table" then
            sessions = {}
        end
        local pending_set = {}
        if type(pending_paths) == "table" then
            for _, path in ipairs(pending_paths) do
                if type(path) == "string" then
                    pending_set[path] = true
                end
            end
        end
        cached = { sessions = sessions, pending_set = pending_set }
        listings[dir] = cached
        return cached, dir
    end

    ---@param info pi.SessionInfo
    ---@param worktree? table
    ---@param sessions_dir? string
    local function add(info, worktree, sessions_dir)
        if type(info) ~= "table" or type(info.path) ~= "string" then
            return
        end
        local existing = by_path[info.path]
        if existing then
            -- The current cwd's list was added first and saw no worktree; a
            -- per-worktree listing can still name it (Neovim may run inside a
            -- linked checkout).
            if type(worktree) == "table" and not existing.worktree_info then
                existing.worktree = worktree.name
                existing.worktree_info = worktree
                merged = true
            end
            return
        end
        ---@cast info pi.ResumeSessionInfo
        local entry = info
        if type(worktree) == "table" then
            entry.worktree = worktree.name
            entry.worktree_info = worktree
            merged = true
        end
        by_path[info.path] = entry
        items[#items + 1] = entry
        if type(sessions_dir) == "string" and not pending_added[info.path] then
            local raw = listings[sessions_dir]
            if raw and raw.pending_set[info.path] then
                pending_added[info.path] = true
                pending[#pending + 1] = { path = info.path, session = entry, dir = sessions_dir }
            end
        end
    end

    local cwd_raw, cwd_dir = list_workspace(nil)
    for _, info in ipairs(filter_top_level_sessions(cwd_raw.sessions, { vim.fn.getcwd() })) do
        add(info, nil, cwd_dir)
    end

    local ok, Worktree = pcall(require, "pi.worktree")
    if not ok or type(Worktree) ~= "table" then
        callback(items, pending)
        return
    end
    local has_list = type(Worktree.list) == "function"
    local has_snapshots = type(Worktree.snapshot_worktrees) == "function"
    if not has_list and not has_snapshots then
        callback(items, pending)
        return
    end

    local repo = nil
    if type(Worktree.detect) == "function" then
        local detected = Worktree.detect(vim.fn.getcwd())
        if type(detected) == "table" then
            repo = detected
        end
    end
    local repo_root = (repo and repo.repo_root) or vim.fn.getcwd()
    local common_dir = (repo and repo.common_dir) or (repo_root .. "/.git")
    -- Workspaces whose manifests can record a child's parentage: Neovim's cwd,
    -- plus (per checkout, below) the repository's main checkout. The main
    -- checkout is what matters while Neovim runs inside a linked worktree or a
    -- subdirectory: a `sub-*` checkout is created from the workspace its parent
    -- session runs in — usually the main checkout — so without consulting that
    -- manifest the dead checkouts come back as one-row partitions.
    ---@type string[]
    local child_manifest_cwds = { vim.fn.getcwd() }
    if type(repo_root) == "string" and repo_root ~= "" and repo_root ~= child_manifest_cwds[1] then
        child_manifest_cwds[#child_manifest_cwds + 1] = repo_root
    end

    --- Child-manifest scopes for one checkout: the shared workspaces plus the
    --- checkout itself (duplicates are harmless — `Manifest.load` caches).
    ---@param checkout string
    ---@return string[]
    local function child_manifest_scopes(checkout)
        local cwds = {}
        for _, cwd in ipairs(child_manifest_cwds) do
            cwds[#cwds + 1] = cwd
        end
        cwds[#cwds + 1] = checkout
        return cwds
    end
    -- The layout lives in exactly one place (`Worktree.worktrees_root`), so the
    -- probe asks the module instead of spelling the directory out — still a plain
    -- directory test: no subprocess, no file read. A module that cannot name its
    -- root (`nil`) leaves the cheap gate open rather than claiming the
    -- repository holds no checkouts; the git listing below decides.
    local worktrees_root = type(Worktree.worktrees_root) == "function" and Worktree.worktrees_root(repo_root) or nil
    local may_have_worktrees = worktrees_root == nil or vim.fn.isdirectory(worktrees_root) == 1
    local has_snapshot_dir = vim.fn.isdirectory(common_dir .. "/pi2-worktree-snapshots") == 1
    -- git's registry of linked worktrees (`<git common dir>/worktrees/<name>`).
    -- A directory probe, so "does this repository have other checkouts?" is
    -- answered without spawning git; it keeps cross-checkout resume working for
    -- repositories whose checkouts were created outside pi.
    local has_linked_registry = vim.fn.isdirectory(common_dir .. "/worktrees") == 1
    if not may_have_worktrees and not has_snapshot_dir and not has_linked_registry then
        -- Nothing to discover here: keep the historical synchronous
        -- single-workspace picker and never spawn git for it.
        callback(items, pending)
        return
    end

    ---@type table<string, table>
    local worktrees = {}
    --- Every linked worktree git reports is a resume candidate, wherever it
    --- lives: a checkout the user created themselves (`git worktree add ../x`)
    --- is as resumable as a pi-managed one. `Worktree.list` already skips
    --- checkouts whose directory is gone, except prunable pi-managed ones whose
    --- transcripts are still worth locating. Managed-ness stays in the info
    --- table (name, base_sha, mode) for the badge, `Ship`/`Apply` and the
    --- session binding — it never decides visibility.
    ---@param entry any
    local function add_worktree(entry)
        if type(entry) ~= "table" then
            return
        end
        local info = {}
        for k, v in pairs(entry) do
            info[k] = v
        end
        local path = type(info.path) == "string" and info.path or nil
        if type(path) ~= "string" or path == "" then
            return
        end
        info.path = vim.fs.normalize(path)
        local prev = worktrees[path]
        -- Keep the richer record (snapshot-only rows and prunable git records
        -- may describe the same checkout).
        if not prev or (type(info.name) == "string" and type(prev.name) ~= "string") then
            worktrees[path] = info
        end
    end

    local list_done = not has_list
    local list_err = nil
    local function apply()
        local sorted = {}
        for _, worktree in pairs(worktrees) do
            sorted[#sorted + 1] = worktree
        end
        table.sort(sorted, function(a, b)
            return tostring(a.path) < tostring(b.path)
        end)
        local function run()
            if list_err ~= nil and list_err ~= "" then
                Notify.warn("Could not list repository worktrees: " .. tostring(list_err))
            end
            for _, worktree in ipairs(sorted) do
                -- Missing/prunable checkouts have no directory, but their
                -- session files still live in the per-cwd agent directory;
                -- History.list_fast() only encodes the path, so this works.
                -- Listings are memoized per sessions directory, so a checkout
                -- that is also Neovim's cwd is not listed/read twice.
                --
                -- Children are dropped here as well as in the cwd list: a
                -- subagent's transcript belongs to `:PiSubSwitch`, and a dead
                -- `sub-*` checkout holding one must not turn into a picker
                -- partition of its own. The scopes cover the case where Neovim
                -- itself runs in a linked checkout or a subdirectory, so the
                -- child row is only recorded in the main checkout's manifest.
                local raw, dir = list_workspace(worktree.path)
                local listed = filter_top_level_sessions(raw.sessions, child_manifest_scopes(worktree.path))
                for _, info in ipairs(listed) do
                    add(info, worktree, dir)
                end
            end
            if merged then
                table.sort(items, function(a, b)
                    return a.modified > b.modified
                end)
            end
            callback(items, pending)
        end
        if vim.in_fast_event() then
            vim.schedule(run)
        else
            run()
        end
    end

    -- Snapshot entries are collected **before** `Worktree.list` hands its reply
    -- to `apply()`: `snapshot_worktrees` is synchronous while git's list may
    -- answer later (or, in a spec, immediately), and `apply()` must never run
    -- against a half-populated candidate set.
    if has_snapshots then
        -- `snapshot_worktrees(cwd)` is synchronous: it returns the checkouts
        -- deleted but still recoverable from a snapshot sidecar.
        local called, snapshots = pcall(Worktree.snapshot_worktrees, vim.fn.getcwd())
        if not called then
            list_err = snapshots
        elseif type(snapshots) == "table" then
            for _, entry in ipairs(snapshots) do
                add_worktree(entry)
            end
        end
    end

    if has_list then
        local called, call_err = pcall(Worktree.list, vim.fn.getcwd(), function(list, err)
            if list_done then
                return
            end
            list_done = true
            if type(list) == "table" then
                for _, entry in ipairs(list) do
                    add_worktree(entry)
                end
            else
                list_err = err
            end
            apply()
        end)
        if not called then
            list_done = true
            list_err = call_err
            apply()
        end
    end

    if not has_list then
        apply()
    end
end

--- Newest resumable session for `cwd` (default: Neovim's cwd), excluding the
--- file currently loaded.
---@param current_session_file? string
---@param cwd? string Workspace to list (the session process cwd, not Neovim's)
---@return string?
local function find_continue_session_path(current_session_file, cwd)
    local History = require("pi.sessions.history")
    local sessions_list = filter_top_level_sessions(History.list(cwd), { cwd or vim.fn.getcwd() })
    for _, session in ipairs(sessions_list) do
        if session.path ~= current_session_file then
            return session.path
        end
    end
    return nil
end

--- Worktree metadata of the session `:PiContinue` runs from, when the
--- continued transcript was recorded in that same checkout.
---
--- The resume picker hands `prepare_resume_target` a row's `worktree_info`, so a
--- deleted checkout is recreated before the session opens. `:PiContinue` only
--- has a transcript, and a checkout deleted underneath the running process
--- (`rm -rf`, `git worktree remove --force` from a shell) leaves a recorded cwd
--- that no longer exists — `Worktree.detect` reads the directory, so nothing can
--- name its repository and worktree afterwards. The live session already holds
--- that metadata (create / resume / bind put it there), and continuing into an
--- *older* transcript of the same workspace means its recorded cwd is exactly
--- that checkout's path. Compared by path, never parsed out of one: a
--- transcript recorded elsewhere gets no metadata it never had.
---@param recorded_cwd string
---@return table? worktree
local function current_worktree_for(recorded_cwd)
    local session = M.get()
    if not session then
        return nil
    end
    local worktree = linked_worktree(session.worktree)
    if not worktree then
        return nil
    end
    local path = type(worktree.path) == "string" and worktree.path or nil
    local repo_root = type(worktree.repo_root) == "string" and worktree.repo_root or nil
    if not path or not repo_root or repo_root == "" then
        return nil
    end
    if not same_path(path, recorded_cwd) then
        return nil
    end
    return worktree
end

--- Open a continued session through the same safe path as `:PiResume` (restart
--- the process when its cwd differs, never reuse the wrong process).
---
--- The target carries the worktree metadata of the checkout this tab runs in
--- (see `current_worktree_for`), so continuing into a session recorded in that
--- checkout recovers it through `prepare_resume_target` when the directory is
--- gone — the same snapshot recovery the picker gets, instead of an in-place
--- resume in a dead cwd.
---@param session_path string
---@param opts? pi.SessionCreateOpts
local function continue_into_session(session_path, opts)
    local info = require("pi.sessions.history").parse(session_path)
    local target = nil
    if type(info) == "table" and type(info.cwd) == "string" and info.cwd ~= "" then
        target = { cwd = info.cwd, session_id = info.id, worktree = current_worktree_for(info.cwd) }
    end
    open_resume_target(session_path, opts, false, target)
end

---@param session pi.Session
---@param state table?
---@return boolean
local function is_empty_session_state(session, state)
    if type(state) ~= "table" then
        return false
    end

    local message_count = type(state.messageCount) == "number" and state.messageCount or nil
    local pending_count = type(state.pendingMessageCount) == "number" and state.pendingMessageCount or nil
    if message_count == nil or pending_count == nil then
        return false
    end

    return message_count == 0
        and pending_count == 0
        and state.isStreaming ~= true
        and state.isCompacting ~= true
        and not session.chat:has_draft()
end

---@param session pi.Session
local function show_no_previous_sessions(session)
    Notify.info("No previous sessions found")
    session.chat:ensure_shown_and_focus_prompt()
end

--- Continue the most recent session for the current cwd.
---@param opts? pi.SessionCreateOpts
function M.continue_session(opts)
    local session = M.get()
    if not session then
        local session_path = find_continue_session_path(nil)
        session = M.get_or_create(opts)
        if not session then
            return
        end
        if not session_path then
            show_no_previous_sessions(session)
            return
        end
        continue_into_session(session_path, opts)
        return
    end

    local sent = session.rpc:send({ type = "get_state" }, function(res)
        vim.schedule(function()
            if M.get() ~= session then
                return
            end
            if not res.success then
                Notify.error(res.error or "Failed to fetch session state")
                return
            end

            local state = res.data or {}
            if not is_empty_session_state(session, state) then
                return
            end

            -- List the workspace the process actually runs in, not Neovim's
            -- cwd (they differ for every worktree session): otherwise the
            -- "most recent conversation" belongs to a different directory.
            local cwd = session._process_cwd or session.cwd
            local session_path = find_continue_session_path(state.sessionFile, cwd)
            if not session_path then
                show_no_previous_sessions(session)
                return
            end

            continue_into_session(session_path, opts)
        end)
    end)
    if not sent then
        Notify.error("Failed to fetch session state")
    end
end

--- Render the resume picker for the collected items (telescope or
--- `vim.ui.select`) and open the chosen session.
---@param items pi.SessionSelectItem[]
---@param opts? pi.SessionCreateOpts
---@param hooks? pi.ResumePickerHooks
function show_resume_picker(items, opts, hooks)
    hooks = hooks or {}
    -- Telescope gets a purpose-built picker (dedicated keybindings plus a
    -- fixed key-hint title); every other backend keeps the generic
    -- vim.ui.select rendering below.
    if open_with_telescope(items, opts, hooks) then
        return
    end

    -- The same rows the telescope finder gets (partition titles included),
    -- computed once: `vim.ui.select` has no dynamic finder, and choosing a
    -- title only reopens the picker. `format_item` reads `row.item.session`
    -- at call time, so background metadata updates still show up here.
    local rows = resume_rows(items, nil)

    vim.ui.select(rows, {
        prompt = "Resume session",
        kind = "pi-resume-session",
        -- Rows carry their session item (with `file`) so a backend that
        -- previews raw session files can find one; other vim.ui.select
        -- implementations ignore extra fields and render via `format_item`.
        -- Same row rendering as the telescope picker above.
        format_item = function(row)
            if row.kind == "session" then
                return format_resume_item(row.item.session)
            end
            return row.text
        end,
        snacks = {
            -- snacks.nvim (if installed) overrides vim.ui.select with its picker.
            -- It has a bug where the list height can be non-integer, crashing
            -- nvim_win_set_config. This `snacks` key is merged into the picker
            -- config and overrides the broken height calculation with math.floor.
            -- Safe to include even if snacks isn't used — the key is just ignored.
            layout = {
                config = function(layout)
                    for _, box in ipairs(layout.layout) do
                        if box.win == "list" then
                            box.height = math.floor(math.max(math.min(#rows, vim.o.lines * 0.8 - 10), 2))
                        end
                    end
                end,
            },
            win = {
                input = {
                    keys = {
                        ["<C-x>"] = { "delete_session", mode = { "i", "n" }, desc = "Delete session" },
                        ["<C-t>"] = { "resume_new_tab", mode = { "i", "n" }, desc = "Open in new tab" },
                    },
                },
                list = {
                    keys = {
                        ["<C-x>"] = { "delete_session", mode = { "n" }, desc = "Delete session" },
                        ["<C-t>"] = { "resume_new_tab", mode = { "n" }, desc = "Open in new tab" },
                    },
                },
            },
            actions = {
                resume_new_tab = function(picker)
                    ---@type pi.SessionSelectItem?
                    local item = nil
                    for _, sel in ipairs(picker:selected({ fallback = true })) do
                        local row = sel.item
                        if type(row) == "table" and row.kind == "session" then
                            item = row.item
                            break
                        end
                    end
                    if not item then
                        return
                    end
                    picker:close()
                    vim.schedule(function()
                        open_resume_target(item.file, opts, true, resume_target_for(item))
                    end)
                end,
                delete_session = function(picker)
                    ---@type pi.SessionSelectItem[]
                    local targets = {}
                    for _, sel in ipairs(picker:selected({ fallback = true })) do
                        local row = sel.item
                        if type(row) == "table" and row.kind == "session" then
                            targets[#targets + 1] = row.item
                        end
                    end
                    if #targets == 0 then
                        return
                    end
                    local n = #targets
                    local msg = n == 1 and "Delete session?" or ("Delete %d sessions?"):format(n)
                    if vim.fn.confirm(msg, "&Yes\n&No", 2) ~= 1 then
                        return
                    end
                    ---@type table<string, boolean>
                    local deleted = {}
                    for _, target in ipairs(targets) do
                        local ok, err = os.remove(target.file)
                        if ok then
                            deleted[target.file] = true
                        else
                            Notify.warn("Failed to delete session: " .. (err or target.file))
                        end
                    end
                    for i = #items, 1, -1 do
                        if deleted[items[i].file] then
                            table.remove(items, i)
                        end
                    end
                    picker:close()
                    if #items == 0 then
                        Notify.info("No sessions remaining")
                        return
                    end
                    -- Reopen instead of refresh: the rows (titles included) are
                    -- recomputed from the surviving items.
                    show_resume_picker(items, opts, hooks)
                end,
            },
        },
    }, function(row)
        if not row then
            return
        end
        if row.kind ~= "session" then
            -- A group title is not resumable: reopen the full list.
            vim.schedule(function()
                show_resume_picker(items, opts, hooks)
            end)
            return
        end
        open_resume_target(row.item.file, opts, nil, resume_target_for(row.item))
    end)
end

--- Show a picker to resume a past session: this cwd's sessions plus the
--- sessions of every linked worktree of the same repository.
---
--- Worktree rows carry their checkout metadata, so opening one restarts the
--- process in that cwd instead of resuming the transcript in the main checkout.
---@param opts? pi.SessionCreateOpts
function M.resume_session(opts)
    collect_resume_sessions(function(sessions_list, pending)
        if #sessions_list == 0 then
            Notify.info("No sessions found")
            return
        end

        ---@type pi.SessionSelectItem[]
        local items = {}
        for i, session in ipairs(sessions_list) do
            items[i] = {
                session = session,
                file = session.path,
                worktree = session.worktree_info,
            }
        end
        ---@type pi.ResumePickerHooks
        local hooks = {}
        if type(pending) == "table" and #pending > 0 then
            -- Start the background fill before opening the picker so its timer
            -- is armed first and `hooks.refresh` is installed by the time the
            -- first tick resolves entries (the timer fires after this stack).
            require("pi.sessions.history_fill").start(pending, function()
                if hooks.refresh then
                    hooks.refresh()
                end
            end)
        end
        show_resume_picker(items, opts, hooks)
    end)
end

--- Detach closed tabs without stopping their backend processes.
function M.cleanup()
    ---@type table<pi.TabId, boolean>
    local valid_tabs = {}
    for _, t in ipairs(vim.api.nvim_list_tabpages()) do
        valid_tabs[t] = true
    end
    local detached = false
    for tab in pairs(tab_session_id) do
        if not valid_tabs[tab] then
            detach_tab(tab)
            detached = true
        end
    end
    for tab in pairs(tab_chats) do
        if not valid_tabs[tab] then
            detach_tab(tab)
            detached = true
        end
    end
    if detached then
        require("pi.ui.sessions").request_refresh()
    end
end

--- Test-only: insert a session into the registry (for bind/detach specs).
---@param session pi.Session
function M._register_for_test(session)
    registry[session.id] = session
end

--- Test-only: bind a chat-less fake session to a tab so get_for_tab(tab)
--- resolves it (todo panel specs exercise per-session state without real RPC
--- processes or chat UIs). No chat is bound; cleaned up by M._reset.
---@param session pi.Session
---@param tab pi.TabId
function M._bind_shim_for_test(session, tab)
    registry[session.id] = session
    tab_session_id[tab] = session.id
    session.attached_tab = tab
    session.tab = tab
end

--- Test-hook shim: a minimal session-like table carrying exactly the fields
--- update_todo_mirror reads (a real pi.Session satisfies the same contract).
--- Typed as `any` so the partial table does not trip the missing-fields check
--- against the full pi.Session class.
---
--- Per-session todo state means the shim must be a REAL object identity: one
--- stable shim per tab (so repeated calls key to the same state, like a tab's
--- real session would), registered in the registry + tab_session_id so the
--- todo panel's viewed-session resolution (get_for_tab) finds it. Cleared by
--- M._reset.
---@type table<pi.TabId, any>
local mirror_shims = {}

---@param tab pi.TabId
---@return any
local function mirror_session_shim(tab)
    local session = mirror_shims[tab]
    if not session then
        session = {
            id = "mirror-shim-" .. tostring(tab),
            attached_tab = tab,
            tab = tab,
            rpc = {
                is_running = function()
                    return false
                end,
                stop = function() end,
            },
        }
        registry[session.id] = session
        tab_session_id[tab] = session.id
        mirror_shims[tab] = session
    end
    return session
end

--- Stable detached shim: never bound to a tab, writes land under its own
--- per-session state and are visible in no tab. Also cleared by M._reset.
---@type any?
local detached_shim

---@return any
local function detached_mirror_shim()
    if not detached_shim then
        detached_shim = {
            id = "mirror-shim-detached",
            rpc = {
                is_running = function()
                    return false
                end,
                stop = function() end,
            },
        }
    end
    return detached_shim
end

--- Test-only hook for the todo-panel mirror (tests/todo_panel_e2e.lua): route
--- a tool result through the same guarded path the event handlers use.
---
--- Variadic so callers can distinguish an absent argument from an explicit
--- nil (impossible with named parameters, where absent and nil are identical):
---   M._update_todo_mirror(tool, result)          — legacy: keyed to a shim
---     session for the current tab (existing callers/tests).
---   M._update_todo_mirror(tool, result, nil)     — detached session (stable
---     shim, never bound to a tab): the state is stored under the shim, so
---     visible in no tab.
---   M._update_todo_mirror(tool, result, tab)     — keyed to a shim session
---     bound to that tab.
---   M._update_todo_mirror(tool, result, session) — a table argument is
---     treated as the session itself (e.g. a real pi.Session object).
---
--- tool_name: string? — tool name, gated through ToolUi.is_todo_tool.
--- result: any — tool result message (details read off result.details, or off
---   the result itself for replayed toolResult messages).
--- tab: pi.TabId|pi.Session|nil — session tab, session object, or nil; see
---   the resolution table above.
function M._update_todo_mirror(...)
    local tool_name, result, tab_or_session = ... ---@type string?, any, any
    local session ---@type pi.Session?
    if select("#", ...) >= 3 then
        if type(tab_or_session) == "table" then
            session = tab_or_session
        elseif tab_or_session == nil then
            session = detached_mirror_shim()
        else
            session = mirror_session_shim(tab_or_session)
        end
    else
        session = mirror_session_shim(current_tab())
    end
    update_todo_mirror(session, tool_name, result)
end

--- Drop the per-session tool-call/todo emission state stashed for a test
--- session so a held reference cannot leak into the next test.
---@param session table
local function clear_session_tool_state(session)
    session._tool_calls = nil
    session._todo_seq = nil
    session._tool_seq = nil
end

--- Test-only reset: stop all sessions and clear registry state.
function M._reset()
    for id, session in pairs(registry) do
        clear_session_tool_state(session)
        if session.rpc and session.rpc:is_running() then
            session.rpc:stop()
        end
        registry[id] = nil
    end
    if detached_shim then
        clear_session_tool_state(detached_shim)
    end
    for tab in pairs(tab_chats) do
        pcall(tab_chats[tab].dispose, tab_chats[tab])
        tab_chats[tab] = nil
    end
    for tab in pairs(tab_session_id) do
        tab_session_id[tab] = nil
    end
    mirror_shims = {}
    detached_shim = nil
    cwd_reservations = {}
    next_temp_id = 0
    -- Keep the global seq coherent with `pi.quickfix`: zeroing our counter
    -- while its `last_applied_seq` stayed high would silently drop the next
    -- run's results (a fresh seq 1 behind the old high-water mark).
    tool_call_seq = 0
    require("pi.quickfix")._reset()
end

--- Set up the TabClosed autocmd (called once from init.setup).
function M.setup_autocmds()
    vim.api.nvim_create_autocmd("TabClosed", {
        callback = function()
            vim.schedule(function()
                M.cleanup()
            end)
        end,
    })

    -- Entering a tab consumes that session's done/error notification: the
    -- user has seen it, so the dot returns to idle.
    vim.api.nvim_create_autocmd("TabEnter", {
        callback = function()
            local session = M.get()
            if session then
                require("pi.ui.sessions").clear_flags(session)
                if session.view_parent_id and session.id then
                    require("pi.ui.sessions").mark_child_completion_seen(session.id)
                else
                    require("pi.ui.sessions").acknowledge_reported_children(session)
                end
            end
        end,
    })

    vim.api.nvim_create_autocmd("VimLeavePre", {
        callback = function()
            for _, session in pairs(registry) do
                Attention.clear_session(session)
                suspend_loop_state(session)
                session.rpc:stop()
            end
        end,
    })

    vim.api.nvim_create_autocmd("VimResized", {
        callback = function()
            for _, session in pairs(registry) do
                if session.chat and session.chat:is_visible() then
                    session.chat:on_resize()
                end
            end
        end,
    })
end

return M
