# Lua API

Everything exposed by the [user commands](../README.md#commands) is also available from Lua. Grab the module once and call into it directly:

```lua
local pi = require("pi")

-- Setup (called once from your config entrypoint)
pi.setup(opts?)

-- Chat lifecycle
pi.show(opts?)                -- open the chat; opts: { layout = "side"|"float" }
pi.toggle(opts?)              -- open or hide the chat
pi.toggle_chat()              -- hide/show the whole π UI of the current tab (chat + side panels)
pi.toggle_layout(cb?)         -- swap side ↔ float; cb runs after the swap completes
pi.is_visible()               -- boolean: is the chat shown in the current tab?
pi.layout()                   -- "side" | "float" | nil

-- Sessions
pi.new_tab()                  -- open a fresh conversation in a new tabpage (:PiNewTab)
pi.continue_session(opts?)    -- load the most recent session for the current cwd
pi.resume_session(opts?)      -- pick a past session for the current cwd; asks
                              -- first when this tab's session is still working
pi.new_session()              -- start a fresh conversation in the current tab
pi.tree()                     -- navigate the session tree (:PiTree)
pi.fork()                     -- new session from a past user message; picks forkable
                              -- messages, then prefills the prompt for re-asking (:PiFork)
pi.clone()                    -- duplicate the current branch into a new session (:PiClone)
pi.sessions()                 -- toggle the live sessions overview (:PiSessions)
pi.worktree_new(opts?)        -- start a fresh session in a new git worktree; opts: { name?, layout? }
pi.worktree_fork(opts?)       -- fork the current conversation into a new git worktree;
                              -- opts: { name?, layout? }
pi.worktree_open(opts?, cb?)  -- start a fresh session in an EXISTING directory (:Pi worktree=<name> /
                              -- :PiNewTab worktree=<name>; `:PiSessions` → n / N); opts:
                              -- { name?, cwd?, repo_cwd?, layout?, new_tab?, create?, tab_after? }. `name` is a managed
                              -- linked checkout; `repo_cwd` scopes it to an explicit repository;
                              -- `create = true` makes it first when it does not exist (the :Pi* commands
                              -- pass it); `tab_after` is the tabpage the new tab is inserted after
                              -- (default: its checkout's block via pi.sessions.tab_order — right after that
                              -- block's last tab, or the end of the tabline while the list is flat);
                              -- `cwd` may be any existing directory — a linked
                              -- worktree (attached as worktree metadata) or the main checkout / plain dir
pi.worktree_branch(branch)    -- put the current worktree session on `branch`, creating it
                              -- when it does not exist
pi.worktree_apply(opts?)      -- review a worktree's patch in the diff-review panel and apply it to
                              -- the main checkout's working tree on accept; opts: { name? }
pi.worktree_ship(opts?)       -- prefill a worktree session's prompt with commit/push/PR
                              -- instructions — never sent; opts: { name? }
pi.worktree_remove(opts?)     -- confirm, snapshot, then remove a worktree; opts: { name? }
pi.worktree_gc(opts?, cb?)    -- run the worktree retention sweep now (also scheduled, deferred,
                              -- after every create); opts: { cwd?, enabled?, max_count?,
                              -- max_age_days?, snapshot_days?, dry_run?, quiet?, skip? }
pi.worktree_sweep_locks(opts?, cb?) -- release `git worktree lock`s THIS plugin set whose owning
                              -- processes are gone; opts: { cwd? }
pi.tasks()                    -- toggle the background tasks panel (:PiTasks): the
                              -- background bash tasks reported by the bg-tasks
                              -- extension, with status and durations (see
                              -- doc/usage.md#background-tasks)

-- Loops
pi.loop_start(opts)           -- start a timed loop in the current session
                              -- (:PiLoop start …); opts: { prompt?, interval?,
                              -- interval_ms?, cron?, at?, tz?, max_iterations?,
                              -- duration?, expires_in_ms?, until_marker?, pace? }; returns
                              -- the loop id, or nil, err
pi.loop_list()                -- every loop of the current session as snapshots
                              -- (empty table when there is no active session)
pi.loop_status(id?)           -- a loop, a list of loops, or nil (id optional
                              -- only when the session has one loop)
pi.loop_pause(id?)            -- pause the loop (current round is not aborted)
pi.loop_resume(id?)           -- resume the loop
pi.loop_run(id?)              -- run the loop once now without moving next_due_at
pi.loop_stop(id?)             -- remove the loop (current round is not aborted)
pi.loop_rounds(loop_id?)     -- recorded rounds for this session's loops,
                              -- newest first (persistent fresh-loop ledger)
pi.loop_history(loop_id?)     -- folded loop ledger: loops / rounds / events,
                              -- including closed loops (:PiLoop console data)
pi.loops()                    -- toggle the Loops panel (:PiLoop)

-- Goals
pi.goal_start(opts)           -- set the session goal and start the first goal turn
                              -- (:PiGoal); opts: string or { objective, done_when?,
                              -- turns?, verify? } (turns 0 = unlimited); returns boolean
pi.goal_status()              -- current session's goal table, or nil
pi.goal_pause()               -- pause the active goal; returns boolean
pi.goal_resume()              -- resume a paused/blocked goal; returns boolean
pi.goal_clear()               -- clear the session goal; returns boolean
pi.goal_edit()                -- open the Goal form; returns boolean
pi.goals()                    -- toggle the Goal panel (:PiGoal)
pi.session_stats(session?)  -- show the stats dashboard for a session: identity (title, file, ID), tokens, cost, cache
                              -- waste, context: current tab's session by default; `s` in :PiSessions
                              -- shows the stats of the session under the cursor (:PiSessionStats)
pi.diff_review(session?)      -- review the git diff of every file changed by a session (:PiDiff);
                              -- `d` in :PiSessions reviews the session under the cursor
pi.set_session_name(name?)    -- set the session display name; without an arg, opens an
                              -- input dialog prefilled with the current name
pi.compact(instructions?, session?) -- manually compact a session (optional guidance); `c` in
                              -- :PiSessions compacts the session under the cursor. The focus
                              -- is recorded, so the compaction block and :PiCompactions
                              -- show what was asked for, and a retry repeats it
pi.compact_abort()            -- abort the compaction that is running (:PiCompactAbort, or a
                              -- double <Esc> while compacting). Returns false and warns
                              -- when no compaction is in flight. The cancellation is not
                              -- a failure: no error notification, and the history shows a
                              -- neutral `Compaction cancelled` notice
                              -- (the record still carries `aborted = true`)
pi.compact_retry()            -- re-run the last aborted/failed compaction with the same
                              -- focus; refused while another compaction runs or when the
                              -- last one succeeded
pi.toggle_auto_compaction()   -- flip automatic compaction on/off in the backend's global
                              -- `compaction.enabled` (`<agent_dir>/settings.json`, default
                              -- `~/.pi/agent/settings.json` — not per-session; a project
                              -- `<cwd>/.pi/settings.json` value overrides it on the next read,
                              -- and other running sessions need a reload or a new session to
                              -- see it); the statusline `compaction` component (a 󰏗 icon)
                              -- shows the state. Silent no-op with no active session
pi.changed_files()            -- string[]: files modified by edit/write tools this session

-- Agent control
pi.abort()                    -- cancel the current agent turn, keep the session alive.
                              -- On a parent session it cascades: all of its sub-sessions
                              -- and their batches are interrupted too; a child that
                              -- already received its task keeps its RPC process, while
                              -- one still spawning is reclaimed. While viewing a
                              -- sub-session it aborts only that child (plus any children
                              -- it spawned);
                              -- the parent is NOT interrupted — a parent blocked in
                              -- wait_subagents wakes up because the child's pending
                              -- batch items are settled as `cancelled`
pi.abort_bash()               -- cancel the running direct bash (!) command
pi.abort_retry()              -- cancel the auto-retry backoff ("Retrying…" state); only
                              -- takes effect while the core is between retry attempts
pi.set_steering_mode(mode)    -- how queued steering messages are delivered: "all" (every
                              -- queued steer after the current turn and its tool calls) or
                              -- "one-at-a-time" (one per turn boundary; backend default)
pi.set_follow_up_mode(mode)   -- how queued follow-up messages are delivered: "all" (every
                              -- queued follow-up at completion) or "one-at-a-time" (one
                              -- per completion; backend default)
pi.stop()                     -- kill the RPC process and close the chat for the current tab;
                              -- when viewing a sub-session, return to the parent first and
                              -- stop only that child

-- Sub-sessions
pi.sub_new()                  -- spawn a background sub-session (:PiSubNew)
pi.sub_switch()               -- picker to switch to a child sub-session
pi.sub_parent()               -- return to parent session from child view
pi.sub_close()                -- return to parent if viewing a child, then close current
                              -- sub-session process (file retained)
pi.sub_view()                 -- picker to view a child sub-session in a read-only float with live streaming (:PiSubView)

-- Prompt input
pi.send_mention(args?, opts?) -- insert an @-mention for the current buffer / selection
pi.attach_image(path)         -- queue an image file as an attachment
pi.paste_image()              -- queue an image from the clipboard (requires img-clip.nvim)
pi.invoke("/command")         -- invoke a backend slash command programmatically

-- Models
pi.cycle_model()              -- step to the next model in the configured (or all) list
pi.select_model()             -- dialog: pick from configured models, then pi's model scope
                              -- (--models/enabledModels), then all models
pi.select_model_all()         -- dialog: pick from every backend-available model

-- Thinking
pi.toggle_thinking()          -- show/hide thinking blocks in the history
pi.cycle_thinking_level()     -- step to the next thinking level
pi.select_thinking_level()    -- dialog: pick a thinking level

-- History blocks
pi.toggle_startup_details()   -- collapse/expand the startup block
pi.toggle_history_blocks()    -- collapse/expand all expandable history blocks, grouped runs included

-- Attention queue
pi.attention()                -- open the oldest queued request, switching tab if needed
pi.attention_count(tab?)      -- integer: pending requests in a tab (current tab if omitted)
pi.attention_total()          -- integer: pending requests across all tabs
pi.attention_state(tab?)      -- full state snapshot for custom UI (hidden_count / tabs[tab].hidden
                              --  report the requests the user minimized; kinds maps a request
                              --  kind to its pending count)
pi.has_attention(tab?)        -- boolean shortcut for attention_count > 0

-- Navigation inside the chat
pi.focus_chat_history()
pi.focus_chat_prompt()
pi.focus_chat_attachments()
pi.scroll_chat_history(direction, lines?)          -- direction: "up" | "down"; lines defaults to 15
pi.scroll_chat_history_to_bottom()
pi.scroll_chat_history_to_first_agent_response()
pi.scroll_chat_history_to_last_agent_response()
pi.goto_turn(direction, count?)                  -- direction: "next" | "prev"; count defaults to 1
pi.goto_file_under_cursor()   -- open the file referenced on the history line under the cursor

-- Debug
pi.toggle_debug()             -- toggle RPC debug logging for the current Neovim session
```

Most functions are no-ops (or warn) when no session is active in the current tab — safe to bind unconditionally. See [Usage](usage.md) and [Keymaps](keymaps.md) for how these fit into a working setup.

## Worktrees

The nine `pi.worktree_*` entry points above are the **only** worktree surface — pi2.nvim ships no worktree-verb user command (the `PiWorktree*` commands were removed), and the user-facing entry point for the first four is the `worktree=<name>` start flag (`:Pi` / `:PiNewTab`). They share their rules: a session inside a worktree refuses to create a nested one, creation releases the fresh checkout again when the session fails to start, creation locks the checkout (`worktree.lock`) and a removal releases that lock, `worktree_apply` never commits and never touches the index, `worktree_ship` never sends the prompt, `worktree_remove` refuses while a live session runs in the checkout and refuses a checkout locked by something other than π, and `worktree_gc` and `worktree_sweep_locks` are the only two with no user-facing entry point at all (no command, no keymap, no row) — they exist for scripts, tests and manual cleanup, and both are silent unless they changed something. `worktree_open` removes nothing — it opens an existing checkout, or creates one when `create = true` and the name is new. `worktree_open` is also the entry point behind `:PiSessions` → `n` / `N`: its `cwd` may be any existing directory, and only a linked worktree becomes worktree metadata (the main checkout, or a directory outside a repository, starts an ordinary session there). With `repo_cwd`, `name` resolution and creation use that explicit repository rather than the current tab's repository; this lets `N` create a sibling from the row's main checkout without treating the current tab's worktree as nested. A `name` is resolved **only** there: a same-named checkout that belongs to a different repository is refused (`Worktree '<name>' belongs to a different repository: <actual repo> (expected <root>)`, or `Cannot determine the repository of worktree '<name>' at <path>` when ownership cannot be established) instead of being handed back, and both `worktree_open` and the resume recovery apply that check. A linked `repo_cwd` is still refused by `Worktree.create`.

```lua
local pi = require("pi")

-- Start a fresh conversation in <repo>/.worktrees/fix-auth, detached at HEAD.
pi.worktree_new({ name = "fix-auth", layout = "side" })

-- Carry this conversation into a new checkout (parent session left untouched).
pi.worktree_fork({ name = "spike" })

-- Fresh session in a checkout that already exists (no create, no remove).
pi.worktree_open({ name = "fix-auth", layout = "side" }, function(session, err) ... end)

-- Same, creating the checkout first when it does not exist (what the :Pi*
-- commands pass) — a taken tab is refused before anything is created.
pi.worktree_open({ name = "fix-auth", create = true, new_tab = false })

-- Resolve/create in an explicit repository, independent of the current tab.
pi.worktree_open({ name = "fix-auth", repo_cwd = "/repo", create = true })

-- An existing directory: a linked worktree keeps its metadata, the main
-- checkout (or a plain project dir) starts an ordinary session there.
pi.worktree_open({ cwd = "/repo/.worktrees/fix-auth", new_tab = false })
pi.worktree_open({ cwd = "/repo" })

-- Git side of the current worktree session.
pi.worktree_branch("feat/auth")

-- These act on the current session's worktree by default, or on a named one.
pi.worktree_apply({ name = "fix-auth" })
pi.worktree_ship()
pi.worktree_remove({ name = "spike" })
```

Each accepts an optional **second argument** — `fun(ok: boolean, err?: string)` — called on the terminal path (except a user-cancelled review or a cancelled removal, which simply report `false`). `pi.worktree_new` / `pi.worktree_fork` / `pi.worktree_open` take `fun(session: pi.Session?, err?: string)` instead, so a script can follow the session they started.

The git layer is a separate module, `require("pi.worktree")`, which is what `pi.worktree_*` and the sub-session spawner call. It never touches buffers, windows or notifications; every function takes a node-style callback `cb(result, err)` and runs git asynchronously:

| Function | Contract |
| --- | --- |
| `Worktree.create(opts, cb)` | `opts { cwd, name?, mode?, base?, setup?, session_id? }` → `cb(info, err)`; creates `<repo>/.worktrees/<name>` detached at `base` (default `HEAD`; a `mode = "subagent"` checkout gets a generated `sub-…` name), ensures `.worktrees/` is ignored (one line, `/.worktrees/`, appended to `<git common dir>/info/exclude` only when `git check-ignore -q --no-index .worktrees/` says no source — `.gitignore`, `info/exclude`, `core.excludesFile` — covers it; the tracked `.gitignore` is never touched and nothing is staged or committed), writes the metadata, **locks the checkout** (unless `worktree.lock = false`; a failed lock removes the fresh checkout and fails the create), copies `.worktreeinclude` ∩ gitignored files and runs `worktree.setup_cmd` unless `setup = false`. `session_id` is recorded in the lock reason. Refuses nested creation, a missing repository/commit and an invalid or existing name. |
| `Worktree.worktrees_root(repo_root)` | `<repo>/.worktrees` — the single owner of the layout: a worktree called `name` lives at `<worktrees_root>/<name>`, and every internal join goes through here rather than repeating the directory name. Deliberately trivial: no existence check, no `mkdir`, no trailing slash; the location itself is fixed at `<repo>/.worktrees/`. |
| `Worktree.resolve_base(opts, cb)` | `opts { kind?, cwd?, repo? }` → `cb(sha, err)`. `kind = "head"` (default) is the commit `cwd`'s checkout is on, `"fresh"` is the repository's remote default branch (`origin/HEAD`, re-fetched at most once per 24 h with a 5 s cap, falling back to the cached ref then local `HEAD`), anything else is a revision (`<rev>^{commit}`). Backs `worktree.base_ref` and a dispatch item's `create.base`. |
| `Worktree.detect(cwd?)` | `pi.WorktreeInfo?` — pure filesystem read (no git subprocess, cached with cheap `stat` revalidation), safe on rendering paths. `kind` is `"linked"` or `"main"`. |
| `Worktree.locate(path)` | `pi.WorktreeLocator?` — `{ repo_root, name, path, git_dir?, missing }` for a checkout that need **not** exist any more, which `detect` cannot answer (it reads the checkout's own `.git` file). Synchronous, filesystem only, no git subprocess, and `nil` instead of an error when nothing matches. Metadata-first: the owning repository is the nearest `.git` marker above the path, and the name is the metadata name of the registry entry under `<git common dir>/worktrees/` that matches **by the `gitdir` file inside it**, not by its directory name, so a checkout `git worktree move` relocated inside the repository still resolves. `<worktrees_root>/<name>` is read off the path only as a last resort, after `git worktree prune` deleted that entry, and only for exactly one valid name component. `nil` for a path outside any repository, one that is neither registered nor in the layout, and for input that is not a non-empty string; `missing` is true when the directory is gone, `git_dir` absent when no registry entry matched. |
| `Worktree.lock_state(info)` | Synchronous, filesystem only, never errors: `{ locked, ours, reason? }` from `<git dir>/locked`. `ours` means the reason starts with `pi2 `. Asking whether a checkout is locked never shells out to git. |
| `Worktree.lock(info, opts, cb)` | `opts { session_id?, pid? }` → `cb(ok, err)`; takes the lock, or refreshes it (unlock, then lock with the new reason). A foreign lock is never touched: `cb(nil, "lock: … is locked (…)")`. Backs the create-time lock and the once-per-session relock that fills in `session` / `pid`. |
| `Worktree.unlock(info, cb)` | `cb(ok, err)` — releases **our** lock; an already-unlocked checkout is success (git's `is not locked` exit 128 is swallowed), a foreign lock is `cb(nil, "unlock: …")` and nothing runs. |
| `Worktree.list(cwd?, cb)` | `cb(entries, err)` — every linked worktree of the repository containing `cwd` (from `git worktree list --porcelain`), each as its `detect()` info plus `head` / `branch` / `detached` / `prunable` / `locked` / `locked_reason` / `managed`, sorted by path. Bare checkouts are skipped; a **prunable** registration (git still knows the path, the directory is gone) is reported with `missing = true` only when `<git common dir>/worktrees/<name>/pi2-worktree.json` proves the checkout is π's — metadata, not the path, is the evidence, so a registration another tool left behind is dropped and a managed checkout is found wherever it was registered, not only under `.worktrees/` — including one that `git worktree move` renamed before it disappeared, because the registry dir keeps the name git gave it at creation and it is the `gitdir` file, not that name, that identifies the checkout. Retention and the resume picker need those entries. Backs the cross-worktree `:PiResume` rows. |
| `Worktree.sweep_locks(cwd, cb)` | `cb({ released, kept, foreign }, err)` — releases the `pi2 ` locks WE set whose recorded pids (`pid`, `nvim`; `0` skipped) are all dead. Keeps a foreign reason, a lock taken on another host, and a lock with no pid field at all. Backs `pi.worktree_sweep_locks` and runs before every retention prune. |
| `Worktree.status(info, cb)` | `cb({ dirty, ahead, head }, err)` — uncommitted changes, commits beyond `base_sha`, current `HEAD`. |
| `Worktree.diff(info, cb, opts?)` | `cb(patch, err)` — `base_sha` → now (untracked files included), or `opts.from` → now for an incremental capture (a reused checkout's new work only). Capture is all-or-nothing: it errors (rather than returning a partial patch) when the worktree has more than 20 000 untracked files or an untracked path a patch cannot represent (a directory holding its own repository). |
| `Worktree.snapshot(info, cb)` | `cb(path, err)` — writes that patch under `<git common dir>/pi2-worktree-snapshots/<name>/`, with the same all-or-nothing capture rules, so a failed snapshot never yields a truncated patch. A `<patch>.json` sidecar (`WorktreeSnapshotMeta`: name, path, repo_root, base_sha, head, created_at) keeps the snapshot self-describing after the checkout is gone. |
| `Worktree.snapshot_gc(repo_root, opts, cb)` | `opts { keep_days?, live_names?, now? }` → `cb(removed, err)` — prunes snapshots of checkouts that are gone: `live_names[name]` keeps every patch of a still-registered checkout, otherwise the newest patch and its sidecar survive while younger than `keep_days`, and older ones (plus the emptied `<name>/` directory) are deleted. Missing directory → `cb(0, nil)`; nothing outside `pi2-worktree-snapshots/` is touched, and only names that pass `validate_name`. |
| `Worktree.latest_snapshot(repo_root, name)` | `{ path, meta? }` — newest snapshot of a worktree (used to restore a missing checkout on resume). |
| `Worktree.probe(target_dir, patch, cb)` | `cb("clean"\|"already"\|"conflict", err)` — `git apply --check`, then `--reverse --check`; nothing is written. Backs `pi.worktree_apply`'s checked apply. |
| `Worktree.apply_patch(target_dir, patch, cb)` | `cb(ok, err)` — `git apply` into `target_dir`'s **working tree only** (no index, no 3-way, no commit). Atomic: a conflicting hunk aborts the whole patch. |
| `Worktree.branch(info, branch, cb)` | Attaches `branch` (creating it, or checking out the existing one). |
| `Worktree.release(info, cb)` | `cb(removed, err)` — removes the checkout **only** when clean, not ahead of base and not locked by something other than π. |
| `Worktree.remove(info, opts, cb)` | `opts { force?, snapshot? }` → `cb(removed, err, snapshot_path)`; `snapshot` defaults to `worktree.snapshot_before_remove`. A foreign lock refuses the removal (nothing is unlocked, nothing removed); our own lock is released first, and a failing unlock aborts. |
| `Worktree.bind(info, fields)` | Synchronous; publishes `{ session_id, session_file }` onto the worktree metadata. |

`WorktreeInfo` is the table every one of these accepts and returns (`kind`, `name`, `path`, `repo_root`, `git_dir`, `common_dir?`, `base_sha?`, `mode?`, `owned?`, `reused?`, `session_id?`, `session_file?`, `managed?`, `locked?`, `lock_reason?`) — persist it (it is JSON-encodable) and hand it back to `status` / `diff` / `remove` later. `owned` marks a checkout the caller created (and may release); `reused` marks one adopted by name instead of created. `managed` is true when the per-worktree git dir carries π's `pi2-worktree.json` metadata — the **only** checkouts retention may prune (`Worktree.list` entries carry it as `managed` plus `locked` / `locked_reason`; a hand-made `git worktree add` checkout is `managed = false` and is never touched). `locked` / `lock_reason` come from `lock_state`. `validate_name(name)` returns `ok, err` for the directory-name rules; `pi.worktree` also exposes `_reset` / `_set_runner` test hooks. Full guide: [Worktrees](worktrees.md) — locks and retention in [Locking and retention](worktrees.md#locking-and-retention).

## Queue modes

`pi.set_steering_mode(mode)` and `pi.set_follow_up_mode(mode)` map to the backend's
`set_steering_mode` / `set_follow_up_mode` RPC commands and mirror the
`:PiSteeringMode [mode]` / `:PiFollowUpMode [mode]` user commands. An invalid
mode is rejected (an error notification), and a success notification reports the
mode now in effect.

- **Steering** controls messages queued while the agent is running (the `steer`
  RPC / `streamingBehavior = "steer"`). `"all"` delivers every queued steer
  after the current assistant turn's tool calls; `"one-at-a-time"` (backend
  default) delivers one steer per turn boundary.
- **Follow-up** controls messages queued for after completion (the `follow_up`
  RPC). `"all"` delivers every queued message once the agent finishes;
  `"one-at-a-time"` (backend default) delivers one per completion.

With no argument the commands read the backend's current value (`get_state`)
and switch to the other mode. The mode is per-session backend state, so — like
thinking level and model (auto-compaction is global backend state, not
per-session), it applies to the current tab's
session and is not cascaded to sub-sessions; a sub-session keeps its own mode
and can be changed from its view.

## Loops

Timed loops are session-scoped: the plugin submits a saved prompt to the current session on an interval or a cron/at wall-clock schedule when the session is idle, or on a model-chosen dynamic interval with `pace = "auto"`. With `context = "fresh"` (or `loop.context = "fresh"`), each round instead runs in a clean dedicated `loop_round` child session created on demand with only that round's prompt and loop metadata; the parent chat gets UI-only trigger/settlement notices. There is no model-facing tool. Loops are persisted per session by default (`loop.persist = true`, directory `loop.persist_dir`, default `stdpath("data")/pi/loops`) and restored when that session is reopened, including after a restart; replacing the conversation discards its saved loops, and `loop.persist = false` disables all loop disk persistence. Persisted records keep `context`, the loop's launch `workspace` and recent round references (a restored `running` round is marked `interrupted`), cron/at records keep their schedule fields (`cron`, optional `tz`, next wall time) with missed occurrences not replayed on restore. State changes follow the rules in [Usage → Loops](usage.md#loops) and the options in [Configuration](configuration.md).

All loop functions require an active session for the current tab. Without one, `pi.loop_list()` and `pi.loop_rounds()` return an empty table, while `pi.loop_history()` and the control functions return `nil, "No active session"` (`pi.loop_start` also returns `nil, err` for validation/limit errors). Returned `pi.Loop`, `pi.LoopSummary` and history tables are snapshot copies, never live internal state.

The round ledger is the persistent journal behind the chat cards, the Loop Console and read-only round access. It currently records **fresh-context** loop rounds and lifecycle events (reuse rounds stay in the session conversation and have no ledger record). Rounds are returned newest first with `loop_id`, `iteration`, `status` (`"running"` | `"completed"` | `"failed"` | `"aborted"` | `"interrupted"`), `title`, `started_at`, `settled_at`, `duration_ms`, optional `session_id`/`session_file`, `headline`/`excerpt`/`error`/`usage` and `backfilled`. Reads fold the ledger under its bounds: the last 4 MiB of the file, at most 200 rounds per loop and 500 events per owner, with `truncated.bytes` / `.rounds` / `.events` plus `rounds_dropped` / `events_dropped` reporting exactly what was dropped — older rounds are never silently vanished or backfilled from manifests/transcripts that predate the ledger. The ledger itself is per session and survives a restart; opening a round through the read-only viewer only reads its recorded transcript, and never revives or spawns a session.

| Function | Signature / returns |
| --- | --- |
| `pi.loop_start(opts)` | `-> string\|nil, string?` — starts a loop and returns its 8-character lowercase-hex id. `opts` accepts optional `prompt` (string; when omitted the loop resolves the default prompt lazily from project `<cwd>/.pi/loop.md` > user `<agent_dir>/loop.md` > builtin — see [Usage → Prompt source](usage.md#prompt-source) — and records `prompt_source`, optional `prompt_path` and optional `prompt_truncated`; an explicit prompt is literal and never reads files), `interval` (duration string or number of ms), `interval_ms` (integer ms), `cron` (strict five-field cron expression string), `at` (strict `HH:MM` 24-hour string, sugar for `M H * * *`), `tz` (IANA time zone string for `cron`/`at`; defaults to `loop.cron.default_tz` or the local time zone), `pace` (`"auto"` or `"fixed"`; default `"fixed"`; `"auto"` lets the model's trailing HTML marker choose the next delay within `loop.self_paced.min_interval_ms`/`max_interval_ms`, and conflicts with `cron`/`at`), `context` (`"reuse"` or `"fresh"`; default `loop.context`, itself `"reuse"`; `"fresh"` runs each round in a clean dedicated `loop_round` child session with no parent conversation history — see [Usage → Context modes](usage.md#context-modes); an explicit value overrides `loop.context`), `max_iterations` (positive integer; `0` rejected), `duration` (duration string or number of ms for expiry — **not** an interval), `expires_in_ms` (integer ms for expiry) and `until_marker` (non-empty string; when set, the loop stops once a non-error, non-aborted round's last assistant visible text contains it as a case-sensitive substring). `cron`/`at` are mutually exclusive with `interval`/`interval_ms`, with `pace="auto"` and with each other; `tz` requires `cron` or `at`; `max_iterations`, `duration`/`expires_in_ms` and `until_marker` work with every schedule. Defaults: interval mode uses `loop.default_interval_ms` (600000 ms), unlimited iterations, 30-day expiry; intervals below 60000 ms clamp to 60s, durations over 30 days and prompts starting with local control commands (`/loop`, `/new`, `/tree`, `/fork`, `/clone`) are rejected; at most 50 active loops per session. |
| `pi.loop_list()` | `-> pi.Loop[]` — sorted snapshot copies: running first, then waiting by `next_due_at` ascending, then paused (creation order breaks ties). Empty table when there is no active session or no loops. |
| `pi.loop_status(id?)` | `-> pi.Loop\|pi.Loop[]\|nil, string?` — with `id` (full id or unique prefix) returns that loop copy; without `id` returns the single loop when one exists, a list copy when several exist, or `nil, "no loops"` when none exist. Ambiguous or missing ids return an error. |
| `pi.loop_pause(id?)` | `-> true\|nil, string?` — pauses the loop; cancels its next scheduled round, leaving a round already running in place. |
| `pi.loop_resume(id?)` | `-> true\|nil, string?` — resumes a paused loop; for an interval loop starts the next round immediately if the session is idle (otherwise after the current round settles); for a cron/at loop waits for the next wall-clock occurrence strictly after resume. |
| `pi.loop_run(id?)` | `-> true\|nil, string?` — runs one extra round now without moving the loop's scheduled `next_due_at`/next wall occurrence; coalesced if busy and subject to `max_iterations`/expiry. |
| `pi.loop_stop(id?)` | `-> true\|nil, string?` — removes the loop; does not abort a running turn. |
| `pi.loop_rounds(loop_id?)` | `-> pi.LoopHistoryRound[]` — recorded fresh-loop rounds, newest first; `loop_id` restricts the list to one loop (exact id only — no prefix resolution). Empty table without an active session or before any round is recorded. |
| `pi.loop_history(loop_id?)` | `-> table\|nil, string?` — the folded ledger snapshot `{ loops = { [id] = meta }, rounds = { [id] = pi.LoopHistoryRound[] }, events = { [id] = pi.LoopHistoryEvent[] }, truncated = pi.LoopHistoryTruncated }` including closed loops; with a non-empty `loop_id` the same three tables are restricted to that loop and the `truncated` block is omitted. `nil, "No active session"` without a session. |
| `pi.loops()` | Toggles the [Loops panel](usage.md#the-loops-panel), same as `:PiLoop` with no arguments. |

The optional `id` in `pause`/`resume`/`run`/`stop` (and `loop_status`) may be omitted only when the session has exactly one loop; full ids and unique prefixes are accepted, while a missing or ambiguous id returns an error.

`pi.Loop` snapshot fields: `id`, `prompt`, `prompt_source` (`"literal"` | `"project"` | `"user"` | `"builtin"`), `context` (always present: `"reuse"` | `"fresh"`), `self_paced` (boolean; true for `pace = "auto"`), optional `workspace` (project working directory the loop was started from; recorded by `pi.loop_start`, carried by snapshots/views and persistence, and omitted for legacy records without it), `interval_ms` (interval loops only; the loop's base interval, which defaults to `loop.default_interval_ms` when omitted and is the fallback delay for self-paced loops; `nil`/omitted for cron/at loops), `created_at`, `expires_at`, `iterations`, `state` (`"waiting"` | `"running"` | `"paused"`), `consecutive_failures`, plus optional `prompt_path` (file the prompt was read from), `prompt_truncated` (true when the 25,000-byte UTF-8-safe cap truncated the file), `max_iterations`, `until_marker`, `next_due_at`, `paused_reason`, `last_started_at` and `last_settled_at`, optional `round_session_id`, `round_session_file` and `round_status` (`"running"` | `"completed"` | `"failed"` | `"aborted"` | `"interrupted"`) for the loop's current/most recent round (in `reuse` mode the round session id/file point at the parent session; in `fresh` mode they point at the per-round clean-context `loop_round` child session), optional self-paced outcome fields `last_delay_ms`, `last_delay_reason`, `last_paced_at` and `last_delay_source` (`"marker"` | `"clamp"` | `"fallback"` | `"extra"`), and for cron/at loops `cron` (the normalized cron expression), optional `tz` (IANA zone; omitted when using the local time zone) and optional `next_wall_ms` (absolute next occurrence as epoch milliseconds). Fresh-context rounds are created only when a round actually fires (no pre-creation, zero setup cost), run serially in the parent's cwd with the parent's pinned model/thinking and extensions/tools/permissions/diff review, are not visible to the Agent's sub-agent tools and do not count against `subagent.max_children`. In `:PiSessions` each loop is one grouped row under its parent (live progress, `R<n>[/<m>]`, latest round headline) rather than per-round child rows, and the round transcripts are reachable read-only through `pi.loop_rounds` / `pi.loop_history`, the Loop Console and the Loops panel's `o`; `loop.keep_rounds` (default `5`) caps only the round manifest rows kept under the session tree while JSONL files and the ledger stay on disk. Cron/at loops schedule strictly after start/settle/resume (no immediate first round), skip nonexistent spring-forward local times, fire fall-back repeated times once at the earlier UTC instant, and coalesce missed occurrences while busy. `pi.loop_list()` and `pi.loop_status()` return these same fields on every snapshot; `pi.LoopSummary` has `total`, `waiting`, `running`, `paused` and optional `next_due_at` (earliest waiting due time) — the statusline `loop` component renders it.

Loops started without a literal prompt resolve the prompt at start and again before every round: edits to `loop.md` take effect on the next round and deleting a file falls back to the next source, while an explicit literal prompt never reads files. Prompt files are plain text with no template substitution, regular files only, truncated UTF-8-safely at 25,000 bytes; project symlinks are rejected, user symlinks are allowed; read/validation problems warn at most once and fall back, and π² never creates or rewrites `loop.md`.

## Goals

Session goals are managed by the bundled goal extension and mirrored per session by `lua/pi/goal.lua` (see [Goal](goal.md)). All functions except `pi.goals()` return `false` (or `nil` for `goal_status`) when there is no active session, and never raise: failures are returned as `nil`/`false`, and only a failure *inside* a session (refused resume, invalid start arguments, unreachable RPC) is reported through notifications. Goal state is the backend's persisted state (`pi2_goal_state` / `pi2_goal_digest` custom entries folded on the active branch); `pi.goal_status()` returns a fresh copy of the mirrored goal, never live internal state.

| Function | Signature / returns |
| --- | --- |
| `pi.goal_start(opts)` | `-> boolean` — sets the current session's goal and starts the first goal turn. `opts` is either the objective string or a table `{ objective = string, done_when? = string, turns? = integer\|string, tokens? = integer\|string, cost? = number\|string, wall? = integer\|string, verify? = string }`. `objective` is required, trimmed, and at most 20000 characters after trimming; multiline objectives are allowed and preserved verbatim. `done_when` defaults to `""` (use the objective as the acceptance bar); `verify` defaults to `""`; `turns` must be a non-negative integer (`0` = no turn budget) and defaults to `goal.default_turns`. The three spend budgets are per goal and `0` means unlimited: `tokens` is a non-negative integer limit on the accumulated turn tokens, `cost` a non-negative USD amount (fractional allowed), and `wall` a non-negative duration — milliseconds as a number, or a string like `90s` / `10m` / `2h` / `1d` — for the accumulated **active** wall time (a number is sent to the backend in whole seconds). The command is sent to the backend as quoted `/goal … --turns N --tokens N --cost X --time <duration>` start arguments, so validation/confirmation happen on the extension side; a local failure (no session, empty objective, invalid turns/tokens/cost/wall, RPC unavailable) returns `false`, and the objective/turns errors that are caught before sending also warn. |
| `pi.goal_status()` | `-> pi.GoalState\|nil` — deep copy of the current session's goal, or `nil` when there is no active session or no goal. Fields: `v = 1`, `id`, `objective`, `done_when`, `verify`, `max_turns` (`0` = unlimited), `turns_used`, `max_tokens` / `max_cost` / `max_wall_ms` (the three spend budgets, `0` = unlimited; a goal edit or `pi.goal_start` patch names them `tokens` / `cost` / `wall`, and `wall` is milliseconds), `no_progress_streak`, `evaluator_failures`, `status` (`"active"` / `"paused"` / `"achieved"` / `"blocked"`), optional `paused_reason` (`"user"` / `"recovered"` / `"budget_exhausted"` / `"no_progress"` / `"evaluator_error"` / `"aborted"` / `"error"`), optional `budget_hit` (`"turns"` / `"tokens"` / `"cost"` / `"wall"`, the dimension that caused a `budget_exhausted` pause), `created_at`, `updated_at`, optional `last_verdict`, `history` (verdict records; capped at 50), `evaluator_usage` (`{ input_tokens, output_tokens, cost }`) and `turn_usage` (`{ input_tokens, output_tokens, cache_read, cache_write, total_tokens, cost }` — the spend of the goal's own turns, summed from their assistant messages and not reported through `appendUsage`, since pi already counts those), `wall_ms_used` (accumulated active milliseconds) and `last_active_at` (epoch ms the running active interval started at, `0` when the goal is not spending wall time). Each verdict record has `turn`, `verdict` (`"done"` / `"continue"` / `"blocked"`), `reason`, `evidence` (string[]), `progress` (boolean), optional `next_step` and `at`, and the optional provenance fields `source` (`"evaluator"` / `"verify"`; absent means the evaluator) and `evaluator_progress` (the evaluator's own `progress` when the record came from the verify gate). A failed verify records two verdicts for the same turn — the evaluator's `done` (`source = "evaluator"`) and the synthetic `continue` (`source = "verify"`, `progress = false`) — so `history` can hold two records with the same `turn`, and `last_verdict` is the verify one. |
| `pi.goal_pause()` | `-> boolean` — sends `/goal pause` to pause the current session's goal; no-op/`false` without a session or RPC. |
| `pi.goal_resume()` | `-> boolean` — sends `/goal resume` (refused for an active/achieved goal or an exhausted budget by the extension). |
| `pi.goal_clear()` | `-> boolean` — sends `/goal clear` to remove the session goal. |
| `pi.goal_edit()` | `-> boolean` — opens the read-only Goal form float (`pi-goal-form`, title `Edit goal`) for the current session's goal; returns `false` when there is no session, when the session has no goal (the form warns `No goal to edit; start one with /goal <objective> ...`), or when the float cannot be opened. Submitting the form sends `/goal __update <base64url>`. |
| `pi.goals()` | Toggles the [Goal panel](ui.md#goal-pigoal), same as `:PiGoal` with no arguments (no return value). |

Goal actions are asynchronous: `pi.goal_pause()` / `resume` / `clear` return once the command is sent, and the mirrored state and statusline/panel update when the extension persists the new state (normally a `pi2_goal_state` entry; a `pi2_goal_digest` is emitted only on startup/branch rehydration).`pi.goal_status()` reads the last mirrored state; it does not call the backend.
