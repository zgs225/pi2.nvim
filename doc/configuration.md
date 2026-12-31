# Configuration

Every option is optional: `require("pi").setup()` with no arguments gives the defaults below, and `require("pi").setup({})` is a complete, working setup. This page is the option index — the canonical `setup()` example first, then one section per block of it.

Options split by how often you have to touch them. **Stable options** — interface, keymaps, behaviour — describe π² itself and rarely change between releases. **Volatile options** follow your pi engine version and provider setup, so expect to edit them when you upgrade pi or add a provider (see [Volatile options](#volatile-options)).

Interface pieces have their own page: [Interface](ui.md). Every key and how to bind your own: [Keymaps](keymaps.md). The volatile side: [Models & providers](models.md).

## The full setup() example

```lua
---@type pi.Options
require("pi").setup({
    -- Interface (rarely changes)

    -- Spinner shown while the agent is working.
    -- Preset name ("classic"|"robot"), array of frames (strings), or
    -- { refresh_rate = ms, frames = { ... } }.
    spinner = "robot",
    -- Show thinking blocks by default.
    show_thinking = true,
    -- Assistant message rendering: "grouped" (default) labels the assistant
    -- once per turn and folds each run of thinking/tool calls — spanning
    -- consecutive assistant messages within the turn, live and on replay — into
    -- one `<Tab>`-expandable summary row; failures and a per-file ledger of
    -- changed files stay visible. "classic" keeps the flat per-block waterfall.
    assistant_render = "grouped",
    -- Per-file ledger rows a collapsed grouped run pins before the
    -- `⋯ +N more files` row; 0 lists every file (failures are never capped).
    assistant_files_max = 10,
    -- Extra blank line between conversation turns (pure whitespace, no drawn rule).
    turn_separator = true,
    -- Append the run's generation speed (`· 58 tok/s`) to the turn's completion
    -- marker in the history; false keeps the duration only.
    turn_stats = true,
    -- Horizontal alignment of user message blocks in the history:
    -- "right" (default) or "left". See doc/usage.md#user-message-alignment.
    user_message_align = "right",
    -- Width bounds of a right-aligned user message box:
    -- `user_message_max_width` is a fraction of the history width (<= 1) or a
    -- column count (> 1), 0 = no cap; `user_message_min_width` is a column
    -- floor, 0 = the content decides.
    user_message_max_width = 0.75,
    user_message_min_width = 24,
    -- Default expand/collapse state for the startup block
    -- (skills, extensions, startup announcements).
    expand_startup_details = false,
    -- Format string passed to os.date for chat message timestamps.
    -- Locale month, non-padded day and time; the year is omitted.
    timestamp_format = Os.is_windows() and "%b %#d, %H:%M" or "%b %-d, %H:%M",

    -- Chat panels
    panels = {
        history = { title = "π" },
        prompt = { title = "prompt", bash_title = "bash" },
        attachments = { title = "attached" },
    },

    -- Inline labels rendered in the chat history. `tool` is the fallback icon;
    -- common tools (bash, read, edit, write, grep, …) use a built-in per-tool
    -- Nerd Font icon and ignore this value.
    labels = {
        user_message = "",
        agent_response = "󰚩",
        system_error = "󱚟",
        tool = "󰻂",
        tool_success = "",
        tool_failure = "",
        steer_message = "󰾘",
        follow_up_message = "󱇼",
        loop_message = "↻",
        goal_message = "◎",
        vision_pending = "󰈈",
        thinking = "󰟶",
        compaction = "󰏗",
        attachment = "",
        attachments = "",
        error = "",
    },

    -- Chat layout
    layout = {
        -- Default layout when opening the chat: "side" or "float".
        default = "side",
        side = {
            -- The edge the chat column is carved out of (ignored in full-tab
            -- mode, where the chat column is the middle of the tab).
            position = "left",
            -- Chat column width: share of the editor width (< 1) or columns (>= 1).
            width = 0.55,
            -- Tab takeover: "always" (the default) takes over any single-window
            -- tab, so the agent owns the tab and your buffer comes back when it
            -- hides; "auto" only takes over a tab whose single window shows an
            -- unnamed, unmodified buffer (a :tabnew window or a start screen
            -- such as NvChad's nvdash); "never" always opens beside your code
            -- (split layout). A tab with several windows is never taken over.
            full_tab = "always",
            panels = {
                -- Show winbars on each panel in side layout.
                history = { winbar = true },
                prompt = { winbar = true },
                attachments = { winbar = true },
            },
        },
        float = {
            -- Width/height: fraction (<1) or columns/lines (>=1).
            width = 120,
            height = 0.85,
            border = "rounded",
        },
    },

    -- Status line in the prompt window
    statusline = {
        -- Components rendered in the prompt statusline.
        -- Entries are built-in component names, literal separators,
        -- or custom component functions.
        layout = {
            left = { "context", "  ", "attention", "  ", "queue", "  ", "goal", "  ", "loop", "  ", "compaction" },
            -- Centered group; has placement priority over left/right.
            center = { "spinner" },
            right = { "model", " · ", "thinking" },
        },
        components = {
            tokens = { icon = "" },
            cache = { icon = "󰆼" },
            cost = { icon = "" },
            compaction = { icon = false, countdown = "near", near = 80 },
            context = { icon = "", warn = 70, error = 90 },
            -- `hidden_icon` replaces the bell when every pending request was
            -- minimized (an ask closed with `q`): still blocked, but nothing
            -- reopens it on its own — :PiAttention does.
            attention = { icon = "󰵚", hidden_icon = "󰆆", counter = false },
            -- provider: "ambiguous" (default) uses ambiguity detection to
            -- attach `@<alias>` when the same model id is served by several
            -- providers, or `@<alias>:<host>` for endpoint ambiguity;
            -- "always" attaches `@<alias>` unconditionally (no host suffix),
            -- "never" keeps the bare id. The suffix is soft-dropped on narrow
            -- windows. provider_aliases maps provider ids to short aliases.
            model = {
                icon = false,
                provider = "ambiguous",
                provider_aliases = { cliproxyapi = "cpa" },
            },
            -- Thinking levels render as lowercase words, colored per level by
            -- default (`PiThinkingOff` … `PiThinkingMax`); per-level
            -- `{ icon, text, hl }` overrides still apply.
            thinking = {
                icon = false,
                colored = true,
                levels = {
                    off = { text = "off" },
                    minimal = { text = "minimal" },
                    low = { text = "low" },
                    medium = { text = "medium" },
                    high = { text = "high" },
                    xhigh = { text = "xhigh" },
                    max = { text = "max" },
                },
            },
            queue = { icon = "⏵" },
        },
    },

    -- Sessions overview (:PiSessions): a live list of all active sessions
    -- (one per tab) — a status dot whose color/animation encodes the state
    -- (busy/compacting/attention/done/error/idle/exited) plus the session
    -- name. See doc/sessions.md.
    sessions_list = {
        -- How the window opens: "side" | "float" explicitly, or "follow" the
        -- current tab's chat layout (default).
        mode = "follow",
        -- Open the list together with the chat (:Pi etc.).
        auto_open = true,
        -- Stacking order inside the side column (lower = higher up).
        order = 1,
        -- Collapse sub-sessions under parent rows by default.
        collapse_subsessions = false,
        -- Side column: "left" | "right" ("top"/"bottom" keep the legacy horizontal row).
        position = "left",
        -- Column width for left/right placement (columns, or a share of the editor width when < 1).
        width = 0.2,
        -- Window height for top/bottom placement (legacy rows).
        height = 12,
        -- Float sizing when the current tab uses the float layout.
        float = {
            width = 0.5, -- fraction (<1) of editor width, or columns (>=1)
            height = 0.4, -- fraction (<1) of editor height, or lines (>=1)
            border = "rounded",
        },
        -- `x` in the list asks before closing, per scope: a sub-session's RPC
        -- process (child row), a session's π tab — process stopped and tabpage
        -- closed (session row), every π tab of a checkout (worktree group
        -- header). All default to true; false closes without the prompt.
        confirm_close_child = true,
        confirm_close_session = true,
        confirm_close_group = true,
    },

    -- Background tasks panel (:PiTasks): a live list of the background bash
    -- tasks reported by the bg-tasks extension (running first, then newest
    -- terminal), with status dots, spinners, and durations. See
    -- doc/usage.md#background-tasks.
    tasks_panel = {
        -- How the window opens: "side" | "float" explicitly, or "follow" the
        -- current tab's chat layout (default).
        mode = "follow",
        -- Open the panel automatically when a background task starts in the
        -- current tab.
        auto_open = true,
        -- Open the panel together with the chat — on screen the moment the
        -- session opens, and again after a layout switch — instead of waiting
        -- for a task. While it is on, the all-tasks-finished auto-close is
        -- disabled: the panel belongs to the chat UI.
        open_with_chat = true,
        -- Stacking order inside the side column (lower = higher up).
        order = 3,
        -- Side column: "left" | "right" ("top"/"bottom" keep the legacy horizontal row).
        position = "right",
        -- Column width for left/right placement (columns, or a share of the editor width when < 1).
        width = 0.2,
        -- Window height for top/bottom placement (legacy rows).
        height = 12,
        -- Note: the float layout is fixed (editor-centered at 0.5 x 0.4 with a
        -- rounded border); width/height/position apply to the side layout only.
    },

    -- Diff review (:PiDiff): inline review of what the agent is about to do,
    -- with notes, context control, and accept/reject keys. See
    -- doc/diff-review.md.
    diff = {
        icons = {
            -- Icon/sign used for diff review notes. Set to false to omit it.
            note = "󰆈",
        },
        -- Visible context around each hunk.
        context = {
            -- Initial visible context around each hunk.
            -- nil means use current 'diffopt' context.
            base = nil,
            -- Lines added/removed by expand/shrink actions.
            step = 5,
        },
        -- How to show diff review keymap hints:
        -- "dialog" or true (default): show compact "?=keymaps" and open an informational keymap dialog with ?.
        -- "winbar": show full inline winbar hints.
        -- false: hide hints and bind no help key.
        keymap_hints = "dialog",
        -- Keymaps active inside the diff review tab.
        keys = {
            accept = "<Leader>da",
            reject = "<Leader>dr",
            edit_note = "<Leader>dn",
            delete_note = "<Leader>dx",
            list_notes = "<Leader>dN",
            expand_context = "<Leader>de",
            shrink_context = "<Leader>ds",
        },
    },

    -- Session diff review (:PiDiff): one floating panel — an outer border
    -- framing the file list and the diff of the selected file — showing
    -- the `git diff` of every file the current session changed. See
    -- doc/diff-review.md.
    diff_review = {
        width = 0.8, -- panel width: fraction (<1) of editor width, or columns (>=1)
        height = 0.8, -- panel height: fraction (<1) of editor height, or lines (>=1)
        border = "rounded",
        list = {
            position = "left", -- file list inside the panel: "left" | "right"
            width = 30, -- file list width in columns
        },
    },

    -- Select/confirm pickers render through vim.ui.select; this styles the
    -- input/info dialog floats.
    dialog = {
        border = "rounded",
        -- Max size: fraction (<1) or columns/lines (>=1).
        max_width = 0.8,
        max_height = 0.8,
        keys = {
            -- Optional dialog keymaps; nil leaves built-in defaults in place.
            confirm = nil,
            cancel = nil,
        },
    },

    -- Markdown rendering of the chat history.
    render = {
        -- "render-markdown" (default, delegates to render-markdown.nvim)
        -- or "builtin" (treesitter + custom drawing).
        engine = "render-markdown",
    },

    -- Keymaps (rarely changes)

    -- Global entry points, registered when setup() runs. `false` on one entry
    -- disables that mapping; `global = false` disables all of them. Each one
    -- wraps the command named in its comment.
    keymaps = {
        global = true,
        toggle = "<leader>ap", -- open in the side layout and focus the prompt
        new_tab = "<leader>aP", -- :PiNewTab
        model = "<leader>am", -- :PiSelectModel
        model_all = "<leader>aM", -- :PiSelectModelAll
        sessions = "<leader>as", -- :PiSessions
        resume = "<leader>ar", -- :PiResume
        tree = "<leader>at", -- :PiTree
        tasks = false, -- :PiTasks — opt-in, no mapping by default
    },

    -- Copy the message or block under the cursor as source text in the
    -- history buffer. `yy` is deliberately NOT remapped — it stays vim's
    -- yank — so this is a key of its own. `false` binds nothing; a key spec
    -- (`{ "gy", modes = "n" }`) or a list of them is accepted.
    copy = {
        key = "gy",
    },

    -- Behaviour (rarely changes)

    -- Attention queue for user-input requests (confirms, selects, etc.)
    attention = {
        -- Auto-open the next pending attention request when the
        -- current tab's prompt is refocused and empty. A blocking
        -- `ask` request ignores this gate and opens as soon as it
        -- arrives for the tab you are looking at.
        -- If false, needs :PiAttention command to pull what's pending.
        auto_open_on_prompt_focus = true,
        -- Notify when the agent finishes a turn, unless history is being
        -- replayed or the user is already looking at this chat / :PiSessions.
        notify_on_completion = true,
    },

    -- Terminal status: report attention and agent run state to the hosting
    -- terminal with the Program Status Protocol (OSC 7501), so a tab
    -- indicator, inbox or notification shows it without watching the screen.
    -- Terminals that do not know the sequence ignore it. See
    -- doc/attention.md#terminal-status-osc-7501.
    terminal_status = {
        -- Report state with OSC 7501; unsupported terminals ignore it.
        enabled = true,
        -- Program identifier sent as `app=` in every state report
        -- (`clear` carries `state=clear` alone).
        app = "pi",
        -- Inside tmux, set the pane options `@pi_status` / `@pi_kind` /
        -- `@pi_msg` / `@pi_app` and pass reports to the outer terminal through
        -- tmux passthrough (`set -g allow-passthrough on` for tmux < 3.9).
        tmux = true,
        -- Inside WezTerm, also emit OSC 1337 SetUserVar (`pi_status`,
        -- `pi_kind`, `pi_msg`).
        wezterm = true,
    },

    -- Buffer reload: what to do when pi modifies a file that is open in a buffer.
    reload = {
        -- "silent" : reload unmodified buffers silently; skip modified ones (default)
        -- "notify" : same as silent, plus a notification listing reloaded/skipped files
        -- false    : disabled — buffers are never touched
        mode = "silent",
    },

    -- Load search-tool results into the quickfix list (never auto-opened; use :copen).
    quickfix = {
        grep = true, -- grep matches (path:line[:col]: text)
        find = false, -- find file list (one path per line)
        glob = false, -- alias of `find` for older pi versions that named the tool `glob`
    },

    -- Double-<Esc> aborts the running agent (same as :PiAbort) or a running
    -- compaction (same as :PiCompactAbort).
    abort = {
        -- Enable the double-<Esc> abort gesture.
        enabled = true,
        -- Window in ms for the second <Esc> to count.
        timeout = 1500,
        -- Hint shown in the statusline center on the first <Esc>.
        message = "Press <Esc> again to abort",
    },

    -- Session tree navigation (:PiTree). Injects the bundled pi extension
    -- (extensions/tree.ts) into every RPC process; requires a pi version
    -- whose extension API exposes ctx.navigateTree.
    tree = {
        enabled = true,
    },

    -- Search-tool steering: the bundled search-tools extension rewrites the
    -- bash tool snippet/description so it stops advertising grep/find, and adds
    -- grep/find/ls guidelines that point the model at the dedicated tools
    -- (whose output is capped and says how to widen a search).
    search_tools = {
        -- Inject the extension into every RPC process (default true). Read at
        -- spawn time, so a change applies to the next session. The extension
        -- also adds the grep output/exclude/max_per_file/word and find
        -- sort/rooted parameters; it only reaches pi2.nvim's own RPC sessions,
        -- never a CLI `pi` run.
        enabled = true,
    },

    -- Git worktree isolation (`pi.worktree_*`; no :Pi command). A worktree
    -- session runs its pi process with a linked checkout
    -- under <repo>/.worktrees/<name> (detached HEAD) as cwd. See
    -- doc/worktrees.md.
    worktree = {
        -- Command run inside a freshly created worktree, before its session
        -- process starts. A string[] executed directly (no shell) with the
        -- worktree root as cwd; nil = no setup step. A non-zero exit keeps
        -- the checkout on disk but fails the creation (no session starts).
        setup_cmd = nil, -- e.g. { "mise", "install" }
        -- Run the `[setup]` commands a repository declares in its own
        -- .pi-worktrees.toml (default false). A cloned repository is untrusted
        -- input, so its commands only run when you say so; a repository that
        -- declares them is reported once while this is off. See
        -- doc/worktrees.md#repository-configuration.
        repo_setup = false,
        -- Base commit new checkouts start from: "head" (default; the commit the
        -- creating session's checkout is on), "fresh" (the repository's remote
        -- default branch, origin/HEAD — re-fetched at most once per 24h, capped
        -- at 5s, falling back to the cached ref then local HEAD), or nothing
        -- else (a per-item revision overrides it, see subagent.worktree). A
        -- repository's .pi-worktrees.toml base_ref overrides both.
        base_ref = "head",
        -- Snapshot a worktree's patch (base commit → now, untracked files
        -- included) before pi.worktree_remove / Worktree.remove deletes it.
        -- When false, the confirmation warns that the work is lost.
        snapshot_before_remove = true,
        -- Take a `git worktree lock` on every checkout we create and unlock it
        -- again when the checkout is removed (default true), so an external
        -- `git worktree prune` / `remove` cannot delete a checkout an agent is
        -- still working in. A reason that is not ours is never touched, and a
        -- foreign lock keeps the checkout on release ("Worktree kept: …").
        lock = true,
        -- Deferred cleanup, scheduled after a checkout is created (never at
        -- startup, never on the create path). ONLY checkouts carrying π's own
        -- <git dir>/pi2-worktree.json metadata are ever pruned: a hand-made
        -- `git worktree add` checkout is never touched. See
        -- doc/worktrees.md#locking-and-retention.
        retention = {
            enabled = true, -- run the sweep after a create
            max_count = 25, -- keep the newest N π-managed checkouts per repository
            max_age_days = 14, -- … prune ones whose checkout directory has not changed for this many days
            snapshot_days = 30, -- keep the snapshots of a removed checkout this many days
            sweep_locks = true, -- release stale π locks before pruning
        },
    },

    -- Sub-sessions (子会话). When enabled (default), injects extensions/subagent.ts
    -- into parent RPC processes so the Agent can spawn and steer child sessions
    -- (children get extensions/subagent-child.ts: a worker system-prompt note only).
    -- Children run as detached background processes with their own session files.
    subagent = {
        enabled = true,
        max_children = 5, -- max live child processes per parent lineage (auto-closes oldest settled child to make room; dead don't count)
        report_mode = "last_message", -- completion report uses child's last assistant output
        default_config = "inherit", -- "inherit" parent model/thinking, or "default"
        -- tools = { "read", "grep", "find", "ls" }, -- child tool allowlist: replaces the whole selection (nil = inherit every tool)
        max_batch_size = 5, -- max items per dispatch_subagents batch
        max_messages_per_run = 5, -- max message_subagent instructions per child run (0 disables the cap)
        message_default_mode = "steer", -- message_subagent delivery when the call states none: "steer" (mid-run) or "queue" (once the child stops)
        batch_timeout_ms = 300000, -- default wait_subagents timeout (5 min)
        batch_ttl_hours = 24, -- retain completed batch records (hours)
        reap_after_minutes = 30, -- minutes a settled child process idles before it is auto-closed (0 disables event-driven reaping)
        reap_sweep_minutes = 10, -- minutes between periodic idle sweeps of settled children (0 disables the sweep)
        show_full_ids = false, -- show full UUIDs in sub-agent tool rows (default: truncated …suffix)
        -- Child checkouts created by a dispatch item's `worktree.create`.
        worktree = {
            -- Run worktree.setup_cmd in a freshly created child checkout
            -- (default false: a dispatch already pays a git checkout plus the
            -- .worktreeinclude copy, and an install per child is expensive). A
            -- dispatch item's `create.setup` overrides it.
            setup = false,
        },
        sessions_list = {
            collapse_children = false, -- collapse sub-sessions by default (alias: collapsed)
            show_dormant = false, -- show closed children in :PiSessions (default: use :PiSubSwitch)
            show_completed = "unread", -- "all" | "unread" | "none" — unread hides agent workers + acknowledged user completions
            show_failed = "unread", -- "all" | "unread" | "none"
        },
        viewer = {
            width = 0.7, -- columns (>=1) or fraction of editor width (<1, default 0.7)
            height = 0.75, -- lines (>=1) or fraction of editor height (<1, default 0.75)
            border = "rounded", -- float border style (default "rounded")
            statusline = true, -- show statusline in float footer (context, model, thinking level; same compact wording)
            worktree = true, -- show which checkout the viewed session ran in as a `󰙅 <name>` footer badge (linked worktrees only; `statusline = false` hides it too)
            -- The title always badges the checkout's git branch (`󰘬 <branch>`, or a
            -- short sha for a detached HEAD, read from the session cwd; nothing
            -- outside a repository). Not configurable.
            todo = {
                enabled = true, -- show the todo footer chunk and the `T` panel
                auto_open = false, -- auto-open the panel when todos first appear (empty → non-empty)
                position = "below", -- panel position inside the viewer: "below" | "above"
                height = 0.35, -- panel height as a fraction of the viewer height
                max_items = 20, -- max todo items shown in the panel
            },
        },
    },

    -- Session todo list and its panel. When enabled (default), pi2.nvim injects
    -- the bundled pi extension (extensions/todo.ts) into every RPC process —
    -- both parent and sub-session children — so the Agent can maintain a session
    -- todo list with a single `todo_write` tool (full-replacement semantics:
    -- every call submits the complete list, an empty array clears it, items
    -- are identified by their content). The extension keeps an unfinished
    -- list in the model's context across turns and compaction (a byte-constant
    -- system-prompt note, a non-destructive per-turn status injection, a
    -- stale-list reminder) and persists it branch-correctly from tool-result
    -- details with a checkpoint fallback. See doc/extensions.md and
    -- doc/usage.md#todo-list. The config is re-read live, so setup() changes
    -- apply without restarting a session.
    todo = {
        enabled = true,
        remind_after_turns = 3, -- turns without a todo_write call before the stale-list reminder fires; 0 disables it
        max_items = 20, -- maximum items per todo list; exceeding it rejects the call so the model keeps the list focused
        panel = {
            auto_open = true, -- open the :PiTodo panel automatically when the session's todo list becomes non-empty
            -- open the panel together with the chat; it then behaves like a manual open (keeps its empty state)
            open_with_chat = true,
            -- Stacking order inside the side column (lower = higher up): the
            -- plan sits above the background tasks.
            order = 2,
            height = 0.5, -- share of the panel's column: fraction (<1), or absolute lines (>=1)
            position = "right", -- side column: "left" | "right"; "above"/"below" keep stacking around the :PiSessions panel
            width = 0.2, -- column width: share of the editor width (<1) or columns (>=1)
            hide_when_empty = true, -- hide the panel while the todo list is empty
        },
    },

    -- Timed loops (/loop, :PiLoop): session-scoped prompts that run again on
    -- an interval or cron schedule with Claude-style safety limits. See doc/usage.md#loops.
    loop = {
        default_interval_ms = 600000, -- 10 minutes when /loop omits the interval
        max_consecutive_failures = 3, -- pause a loop after this many consecutive error turns
        context = "reuse", -- per-round context mode: "reuse" (session conversation) or "fresh" (clean loop_round child session per round)
        keep_rounds = 5, -- keep the latest N fresh round manifest rows per loop (round JSONL files are kept)
        persist = true, -- persist loops per session and restore them when the session is reopened
        persist_dir = nil, -- per-session loop state directory (nil = stdpath("data")/pi/loops)
        cron = {
            default_tz = nil, -- IANA time zone for cron/at loops when tz= is omitted (nil = local time zone)
            jitter_ms = 0, -- maximum random delay added to cron occurrences in ms (0 = off)
        },
        self_paced = {
            min_interval_ms = 60000, -- minimum delay for pace=auto loops in ms
            max_interval_ms = 3600000, -- maximum delay for pace=auto loops in ms
        },
        panel = {
            position = "right", -- side column: "left" | "right"
            width = 0.2, -- column width: share of the editor width (< 1) or columns (>= 1)
            height = 0.35, -- panel height: share of its column (< 1) or lines (>= 1)
            order = 1, -- stacking order inside the side column (lower = higher up)
            auto_open = true, -- open when the current tab's session gets a loop
            open_with_chat = false, -- also open together with the chat
        },
        -- Loop Console (:PiLoop console) float: fraction (< 1) or columns/lines (>= 1),
        -- sized against the usable editor area with a minimum-size floor,
        -- and a border style or string[] border array.
        console = {
            width = 0.85,
            height = 0.8,
            border = "rounded",
        },
    },

    -- Session goals (/goal, :PiGoal): one persistent objective per session,
    -- judged by an independent evaluator with optional verify gate and
    -- guardrails. Injects extensions/goal.ts into parent RPC processes when
    -- enabled. Options reach already-spawned processes via the runtime JSON
    -- file PI_NVIM_GOAL_FILE and are re-read live. See doc/goal.md.
    goal = {
        enabled = true, -- inject bundled extensions/goal.ts into parent RPC processes
        default_turns = 100, -- default turn budget when --turns / opts.turns is omitted (0 = unlimited)
        max_tokens = 0, -- goal-wide turn-token budget (input + output + cache); 0 = unlimited
        max_cost = 0, -- goal-wide turn-cost budget in USD (may be fractional); 0 = unlimited
        max_wall_ms = 0, -- goal-wide ACTIVE wall-time budget in ms (paused time is not counted); 0 = unlimited
        no_progress_limit = 3, -- pause when this many consecutive continue verdicts report progress=false (0 disables)
        evaluator = {
            model = nil, -- evaluator model as "provider/modelId"; nil = the current session's model
            thinking_level = "low", -- thinking level for the independent evaluator
        },
        evaluator_max_chars = 20000, -- bound on the evaluator's goal brief + turn transcript excerpt
        evaluator_timeout_ms = 120000, -- deadline for one evaluator reply; a timeout counts as a failed evaluation
        verify_timeout_ms = 120000, -- timeout for the verify command run through sh -c in the session cwd
        verify_max_output_bytes = 8192, -- capture cap for verify output fed back on failure
        stop_policy = {
            command = "", -- optional sh -c hook that can override the evaluator's verdict ("" = off)
            timeout_ms = 30000,
        },
        resume_policy = "recovered", -- an active goal found on a loaded branch: "recovered" pauses it, "auto" continues
        panel = {
            position = "right", -- side column: "left" | "right"
            width = 0.2, -- column width when it owns the column: share of editor width (< 1) or columns (>= 1)
            height = 0.4, -- panel height: share of its column (< 1) or lines (>= 1)
            order = 2, -- stacking order inside the side column (lower = higher up)
            auto_open = true, -- open without stealing focus when the active session has an active goal
            open_with_chat = false, -- also open together with the chat
        },
    },

    -- Compaction observability and the bundled pi2-compaction extension.
    -- See doc/usage.md#compaction-timeline and doc/extensions.md.
    compaction = {
        -- The compaction timeline panel.
        panel = {
            -- "float" (default) or "side" (the tab's right column).
            mode = "float",
            -- Float width in columns ("side" uses it as the column width).
            width = 100,
            -- Float height in rows.
            height = 22,
            -- Stacking order inside the side column (no visual effect in float mode).
            order = 4,
        },
        -- The bundled extensions/compaction.ts. Every option is re-read from a
        -- runtime file on each compaction event, so setup() changes apply live.
        extension = {
            -- Inject the extension into every pi process (default true).
            enabled = true,
            -- L1: bound pi's default summary input, no LLM.
            cleaner = {
                enabled = true,
                -- Keep at most this many read paths (most recent first).
                max_read = 50,
                -- Keep at most this many modified paths (written + edited).
                max_modified = 100,
                -- Drop OS temp dirs, pi subagent artifacts and editor run files.
                drop_temp = true,
                -- Drop build output, caches, lockfiles and dependency directories.
                drop_build = true,
                -- Strip <read-files>/<modified-files> from previousSummary before
                -- the update prompt (they are appended again by pi afterwards).
                strip_previous_lists = true,
            },
            -- L2: take over summary generation (opt-in; pi's summarizer stays the
            -- default). Structured sections, evidence tags, dedupe, language,
            -- protected literals, fallback to pi on any failure.
            checkpoint = {
                enabled = false,
                -- "provider/modelId" for the summary request; nil = session model.
                model = nil,
                -- nil = session thinking level.
                thinking_level = nil,
                -- "auto" (conversation language) | "english" | "conversation".
                language = "auto",
                -- Soft length target for the summary body (200…6000).
                max_words = 1500,
            },
            -- L3: inject a compact [pi2 state] snapshot into the first request
            -- after a compaction (todo / background tasks / sub-agents / git).
            state = {
                enabled = true,
                max_tokens = 1000,
            },
            -- L4: replace old tool results with pointers at a turn boundary
            -- (opt-in; pi still keeps the originals in the session JSONL).
            prune = {
                enabled = false,
                high_water = 0.7,
                min_turns = 8,
            },
            -- Detect a third-party compaction extension taking over and say so once.
            owner = {
                detect = true,
            },
        },
    },

    -- Auto session titles. When enabled (default), the bundled pi extension
    -- (extensions/title.ts) gives an unnamed session a display name in two
    -- phases: right after the first turn of a run it asks a model for a short
    -- draft title from the cleaned user message (or, when the session has no
    -- user message at all, from the objective recorded by the session's
    -- earliest pi2_goal_state entry that carries one, done-when included), and
    -- once the run settles it refines that title from the tail of the
    -- conversation (the last messages plus the files/commands the agent
    -- touched). The name is persisted via pi.setSessionName() and then appears
    -- in :PiSessions / :PiResume — while it is being generated, the session's
    -- row animates a spinner. Generation is fire-and-forget (never blocks the
    -- agent loop) and user-set names (:PiSessionName / `r`) are never
    -- overwritten, including when a rename lands while a title request is in
    -- flight. Failures are recorded on the session rather than swallowed.
    -- See doc/sessions.md#auto-session-titles; the config is re-read live, so
    -- setup() changes apply without restarting a session.
    title = {
        enabled = true,
        max_chars = 40, -- codepoint ceiling (a backstop behind max_width)
        max_width = 32, -- display-column ceiling: a CJK title gets ~16 characters
        lang = nil, -- nil (default) = title language follows the conversation, e.g. "zh-CN"
        model = nil, -- pinned generation model ("provider/modelId"); nil = the session's own model
        refine = true, -- refine the draft once, when the run settles
        refine_after_turns = 2, -- ...but not before the session has this many turns
        avoid_siblings = 12, -- recent titles of this project fed in as "do not reuse" examples; 0 = off
    },

    -- Prompt buffer behavior.
    prompt = {
        -- Keys bound in the prompt buffer. `cycle_thinking` steps the current
        -- model's thinking level in insert and normal mode (default `<Tab>`);
        -- set false to bind nothing (so Neovim's default insert <Tab> applies).
        keys = {
            cycle_thinking = "<Tab>",
        },
        -- Readline-style recall of previously submitted prompts, scoped per
        -- workspace (the cwd the session started in).
        history = {
            -- Record submissions and allow recalling them with
            -- <C-p>/<C-n> and <Up>/<Down>.
            enabled = true,
            -- Maximum entries kept per workspace; oldest are dropped first.
            max = 500,
        },
        -- Unsent-draft persistence across restarts, scoped per workspace
        -- (like history: a draft typed in one project stays there).
        draft = {
            enabled = true,
        },
        -- Intercept paste in the prompt: when the system clipboard holds an
        -- image, attach it (like :PiPasteImage) instead of inserting text.
        -- Requires img-clip.nvim; plain-text pastes are never affected.
        paste_image = true,
        -- Compress image attachments before sending (external tool required:
        -- sips on macOS, ImageMagick magick, or ffmpeg; without one the
        -- original image is attached silently).
        image_compress = {
            -- Master switch.
            enable = true,
            -- Longest side in pixels; larger images are downscaled. 0 = no resize.
            max_dimension = 1568,
            -- jpeg/webp quality 0-100 (PNG is lossless and ignores this).
            quality = 80,
            -- "keep" (input format), "jpeg", "png", or "webp" (webp degrades
            -- to "keep" when only sips is available).
            format = "keep",
            -- "auto" (probe sips → magick → ffmpeg) or a tool name.
            tool = "auto",
            -- "all" = also compress dropped/attached files; "clipboard" = only
            -- clipboard pastes. svg and gif are never touched.
            scope = "all",
        },
    },

    -- Zen mode for composing larger prompts
    zen = {
        -- Prompt width in columns. nil = textwidth if set, otherwise 80.
        width = nil,
        keys = {
            -- Key to enter/exit zen mode.
            toggle = nil,
            -- Additional keys that only exit zen mode.
            exit = nil,
        },
    },

    -- The bundled ask tool: the model blocks on a bounded set of
    -- multiple-choice questions answered in a float (see doc/ask.md).
    ask = {
        enabled = true, -- default on; false hides the tool from the model entirely (live, next turn)
        max_questions = 4,
        max_options = 4,
        allow_free_text = true,
        timeout_ms = nil, -- nil = wait forever; a number cancels the ask on timeout
        ui = "float", -- currently only "float"
        keys = {
            down = "j",
            up = "k",
            next_question = "l",
            prev_question = "h",
            first = "gg",
            last = "G",
            select = "<CR>",
            toggle = "<Space>",
            clear = "x",
            free_text = "i",
            submit = "ZZ",
            -- Close the float without answering: the request stays queued and
            -- :PiAttention reopens it. A cancel spec that lists this key wins
            -- (an older config keeping `q` in `cancel` still cancels).
            hide = "q",
            cancel = { "<Esc>", "ZQ" },
        },
    },

    -- Verb pairs for status messages, picked randomly per run.
    verbs = {
        -- When true, user pairs are appended to the built-in list;
        -- when false, they replace it.
        use_defaults = true,
        pairs = {
            { "Rewriting in Rust", "Rewrote in Rust" },
            { "Making no mistakes", "Made no mistakes" },
            -- … 15 built-in pairs in total, see the table below
        },
    },

    -- Extension setWidget hook. Return a custom block to render inline
    -- in history, or nil to ignore. Not called for `:startup` widgets.
    on_widget = nil,

    -- @-mention completion (`@` in the prompt): glyphs, compact labels and the
    -- directory-first ordering of a trailing-slash query. A label is the
    -- shortest unique trailing path (`pi/init.lua`, detail `lua/`), and a
    -- directory keeps its trailing slash.
    completion = {
        -- Glyph before the label, in the completion popup and in the prompt
        -- label (nvim-web-devicons, then mini.icons, then a built-in table;
        -- both need a Nerd Font).
        icons = true,
        -- Basename plus level-by-level parent disambiguation instead of the
        -- full path. false labels every candidate with its whole path.
        compact_paths = true,
        -- A query ending in "/" lists matching directories before files.
        dir_first = true,
        -- Draw a finished @mention in the prompt as glyph + compact label. An
        -- display only: the buffer text, yanks and the sent message keep the
        -- real path.
        prompt_labels = true,
    },

    -- Custom dynamic @-mention providers (see doc/usage.md, "Dynamic mentions").
    -- name -> function returning context text, or a spec table
    -- { fn = ..., description = ..., lang = ... }.
    mention_providers = {},

    -- Models & providers (changes with your engine setup)

    -- pi CLI invocation. Extra args are inserted before `--mode rpc`.
    -- Args that conflict with RPC mode (`--mode`, `--print`, `--help`, etc.)
    -- are dropped with a one-time warning. Some flags are gated on the pi
    -- version — see "CLI args and version gating" below.
    cli = {
        bin = "pi",
        args = {},
    },

    -- Optional protocol adapter hooks for non-π RPC backends.
    -- See doc/extensions.md, "Adapting RPC backends".
    rpc = {
        map_command = nil, -- fun(cmd, ctx): cmd|nil
        map_event = nil, -- fun(msg, ctx): msg|nil
    },

    -- Enable RPC debug logging to `stdpath("log")/pi/<session>/rpc.log`.
    debug = false,

    -- Override the agent directory used for session lookup.
    -- Defaults to $PI_CODING_AGENT_DIR or ~/.pi/agent.
    agent_dir = nil,

    -- Backend prewarming. The `pi --mode rpc` child costs 1.3-2.8 s to boot
    -- (bun, pi core, the bundled extensions) while the chat UI is interactive
    -- in ~110-150 ms, so `"vim_enter"`spawns one for the current tab after
    -- startup and the first session adopts it. `"on_first_open"` keeps the
    -- old behaviour (the boot lands on the keypress), `"off"` disables it.
    -- An unadopted warm process is stopped after 120 s or at exit.
    startup = {
        prewarm = "vim_enter",
        prewarm_delay_ms = 0,
    },

    -- Models and thinking level for new sessions. `cycle` is what
    -- :PiCycleModel and the :PiSelectModel picker walk through; each entry is
    -- either a string (exact ID or "provider/modelId") or a table:
    --   { match = "opus", latest = true }
    --   { match = "gpt-5.3-codex", exact = true } or just "gpt-5.3-codex"
    -- nil everywhere means "let the engine decide". See doc/models.md.
    models = {
        cycle = nil,
        default = nil, -- "provider/modelId" or a bare model id, applied to new sessions
        thinking = nil, -- "off"|"minimal"|"low"|"medium"|"high"|"xhigh"|"max"
    },

    -- Vision fallback for non-vision main models. When `model` is set
    -- ("provider/modelId") and the current main model cannot see images,
    -- attached images are described by this vision-capable model first and
    -- the description replaces the images in the user message (rendered as a
    -- dedicated block in the history). While active, the main model is also
    -- told via a byte-constant system-prompt note that attached images
    -- arrive as descriptions and that reading image files returns a
    -- description, so it answers pasted images and proactively reads
    -- screenshots. Any failure fast-fails the submission
    -- and restores the prompt text and attachments. Disabled when unset.
    -- See doc/usage.md#vision-fallback.
    vision = {
        -- model = "google/gemini-2.5-pro",
        -- Statusline text while the description is being generated; %s
        -- expands to the vision model id (default: "Describing images…").
        -- status_message = "Vision: %s…",
    },

    -- Completion-wake policy for the background-bash extension. A completion
    -- that would buy a provider request (while the agent is idle, or after its
    -- final answer) is spent under a policy rather than per event; a report
    -- that rides a turn already making a request is always free.
    background_tasks = {
        -- May a completion buy a turn? "never" (default) delivers it on a later
        -- turn without starting one; "budgeted" allows `wake_budget` paid turns
        -- per prompt; "failure" only when the burst contains a failure;
        -- "always" buys one on every completion. The old `wake_on_idle` key is
        -- still read as a fallback.
        wake_on_completion = "never",
        -- Paid turns allowed per user prompt under "budgeted" and "failure"
        -- (0…10). Replenished by the next user input, not by a clock.
        wake_budget = 2,
        -- Hold a paid turn when the last request is older than this, because it
        -- would re-read the conversation uncached. Default 300000 = the
        -- 5-minute prompt-cache lifetime; 0 disables the window.
        wake_cache_window_ms = 300000,
    },
})
```

## Interface (rarely changes)

What you see: layout, the side panels, the statusline, how the history is drawn, and the diff review surface. The `todo` and `compaction` tables mix interface keys with behaviour ones (panel and tool share one table), so `todo.panel.*` and `compaction.panel.*` are documented under [Behaviour](#behaviour-rarely-changes).

### Layout and panels

| Option | Default | What it does |
|---|---|---|
| `layout.default` | `"side"` | Layout used when the chat opens: `"side"` (three columns) or `"float"`. |
| `layout.side.position` | `"left"` | Edge the chat column is carved out of in split mode. |
| `layout.side.width` | `0.55` | Chat column width: share of the editor width (`< 1`) or columns (`>= 1`). |
| `layout.side.full_tab` | `"always"` | Tab takeover: `"always"` takes over any single-window tab (the agent owns the tab, the buffer returns when it hides), `"auto"` only a tab whose buffer is unnamed and unmodified (a `:tabnew` window or a start screen), `"never"` keeps the split layout. |
| `layout.side.panels.history.winbar` | `true` | Winbar on the history window (`prompt` and `attachments` likewise). |
| `layout.float.width` | `120` | Chat float width: columns (`>= 1`) or share of the editor width (`< 1`). |
| `layout.float.height` | `0.85` | Chat float height: lines (`>= 1`) or share of the editor height (`< 1`). |
| `layout.float.border` | `"rounded"` | Border style of the chat float. |
| `panels.history.title` | `"π"` | Title of the history window. |
| `panels.prompt.title` | `"prompt"` | Title of the prompt window. |
| `panels.prompt.bash_title` | `"bash"` | Title of the prompt window while it is in bash mode. |
| `panels.attachments.title` | `"attached"` | Title of the attachments window. |
| `sessions_list.mode` | `"follow"` | Window kind: `"side"`, `"float"`, or `"follow"` the current tab's chat layout. |
| `sessions_list.auto_open` | `true` | Open the session list together with the chat. |
| `sessions_list.order` | `1` | Stacking order inside the side column (lower = higher up). |
| `sessions_list.collapse_subsessions` | `false` | Collapse sub-sessions under their parent row by default. |
| `sessions_list.position` | `"left"` | Side column: `"left"` or `"right"`. |
| `sessions_list.width` | `0.2` | Column width: share of the editor width (`< 1`) or columns (`>= 1`). |
| `sessions_list.height` | `12` | Window height for the legacy `"top"`/`"bottom"` placement. |
| `sessions_list.float` | `0.5`, `0.4`, `"rounded"` | `width`, `height`, `border` when the tab uses the float layout. |
| `sessions_list.confirm_close_child` | `true` | Ask before `x` stops a sub-session's process. |
| `sessions_list.confirm_close_session` | `true` | Ask before `x` stops a session's process and closes its tabpage. |
| `sessions_list.confirm_close_group` | `true` | Ask before `x` closes every π tab of a checkout. |
| `tasks_panel.mode` | `"follow"` | Window kind: `"side"`, `"float"`, or `"follow"`. |
| `tasks_panel.auto_open` | `true` | Open the background-task panel when a task starts in the current tab. |
| `tasks_panel.open_with_chat` | `true` | Open it together with the chat; while on, the all-tasks-finished auto-close is disabled. |
| `tasks_panel.order` | `3` | Stacking order inside the side column. |
| `tasks_panel.position` | `"right"` | Side column: `"left"` or `"right"`. |
| `tasks_panel.width` | `0.2` | Column width: share of the editor width (`< 1`) or columns (`>= 1`). |
| `tasks_panel.height` | `12` | Window height for the legacy `"top"`/`"bottom"` placement. |
| `loop.panel.position` | `"right"` | Side column of the Loops panel: `"left"` or `"right"`. |
| `loop.panel.width` | `0.2` | Column width when it owns the column: share of the editor width (`< 1`) or columns (`>= 1`). |
| `loop.panel.height` | `0.35` | Panel height: share of its column (`< 1`) or lines (`>= 1`). |
| `loop.panel.order` | `1` | Stacking order inside the side column (lower = higher up). |
| `loop.panel.auto_open` | `true` | Open the Loops panel when the current tab's session gets a loop; an auto-opened panel closes when the last loop is removed unless focused. |
| `loop.panel.open_with_chat` | `false` | Also open the Loops panel together with the chat. |
| `goal.panel.position` | `"right"` | Side column of the Goal panel: `"left"` or `"right"`. |
| `goal.panel.width` | `0.2` | Column width when the Goal panel owns the column: share of the editor width (`< 1`) or columns (`>= 1`). |
| `goal.panel.height` | `0.4` | Panel height: share of its column (`< 1`) or lines (`>= 1`). |
| `goal.panel.order` | `2` | Stacking order inside the side column (lower = higher up). |
| `goal.panel.auto_open` | `true` | Open the Goal panel when the current tab's session has an active goal, without stealing focus. |
| `goal.panel.open_with_chat` | `false` | Also open the Goal panel together with the chat (opens without stealing focus and does not clear the closed-goal suppression). |
| `loop.persist` | `true` | Persist loops per session file and restore them when that session is reopened (including after a restart); `false` disables all loop disk persistence (no reads or writes). |
| `loop.persist_dir` | `nil` | Directory for per-session loop state; `nil` uses `stdpath("data")/pi/loops`. |
| `diff_review.width` | `0.8` | `:PiDiff` panel width: share (`< 1`) or columns (`>= 1`). |
| `diff_review.height` | `0.8` | `:PiDiff` panel height: share (`< 1`) or lines (`>= 1`). |
| `diff_review.border` | `"rounded"` | Border style of the `:PiDiff` panel. |
| `diff_review.list.position` | `"left"` | File list inside the panel: `"left"` or `"right"`. |
| `diff_review.list.width` | `30` | File list width in columns. |
| `dialog.border` | `"rounded"` | Border of the `vim.ui.select`-style picker floats. |
| `dialog.max_width` | `0.8` | Max picker width: share (`< 1`) or columns (`>= 1`). |
| `dialog.max_height` | `0.8` | Max picker height: share (`< 1`) or lines (`>= 1`). |
| `dialog.keys.confirm` / `.cancel` | `nil` | Override the picker's confirm/cancel keys; `nil` keeps the built-ins. |

The side layout is **three columns**: the chat column, a left column and a right column for the panels. `sessions_list.position` / `tasks_panel.position` / `todo.panel.position` choose the column, `order` decides who stacks above whom (sessions → todo → tasks → compactions), and the first panel of a column owns that column's `width` — so `sessions_list.width` sizes the left column and `tasks_panel.width` the right one. A column exists only while a panel holds it; the chat column absorbs whatever they leave (and is the only flexible column when a tab is taken over, see [Chat & layouts](usage.md#chat--layouts)).

**Opening a panel with the chat**: `sessions_list.auto_open`, `tasks_panel.open_with_chat` and `todo.panel.open_with_chat` all hook the same point — the moment the chat's windows are created — so the panel is on screen as soon as the session opens (and again after `:PiToggleLayout` / `:PiToggleChat` re-shows the chat). They differ in what happens afterwards: the sessions list is unrelated to panel data, a chat-opened todo panel behaves like a manual open (it keeps its empty state instead of closing when the list empties), and a chat-opened tasks panel is exempt from the all-tasks-finished auto-close. `tasks_panel.auto_open` / `todo.panel.auto_open` are the data-driven counterparts (open when a task starts / when the first todo arrives) and can be combined with `open_with_chat`.

**Where the chat opens** — `layout.side.full_tab`, three modes. `"always"` (the default) takes the tab over: the agent owns it, and the buffer that was there comes back, with its cursor and window options, when the agent hides (`:PiToggleChat` / `:PiStop`). A tab with **several windows** is never taken over — the agent opens a new tab instead of squeezing into one window of your split. `"auto"` is the narrower version: it takes over only a tab whose single window shows an **unnamed, unmodified** buffer (a fresh `:tabnew` window, or a start screen such as NvChad's `nvdash`) and uses the split layout for a tab that shows a file. `"never"` always uses the split layout, with your file on one side and the chat on the other, and the chat column keeps `layout.side.width`. A taken-over tab ignores `layout.side.width`: the chat column is the flexible one, absorbing whatever the side columns leave, and it never drops below 40 columns. Code is viewed on demand rather than beside the chat — `gf` on a path in the history opens the file in its own tab (see [Usage → Open file under cursor](usage.md#open-file-under-cursor)), so nothing ever carves width out of the agent column. Taking a tab over is a property of the **tab**, not of one conversation: resuming a session that runs in another directory (another worktree, or any session recorded elsewhere) restarts the backend process, so the chat is torn down and rebuilt in the same tab — the rebuilt chat takes the same window over again instead of carving a new column out of it, which is what used to leave an empty column between the chat and the side panels.

`layout.default`, `layout.side`, and `layout.float` each also accept a **function** returning the value, so you can compute sizes from `vim.o.columns` / `vim.o.lines` at open time. A function-return for `side`/`float` is deep-merged over the defaults, so returning a partial table is fine.

`panels.<panel>.name` takes a `fun(tab_id): string` that computes the underlying buffer name per tab — useful for distinguishing multiple π conversations in `:buffers`, statuslines, or tab bars.

### History rendering

| Option | Default | What it does |
|---|---|---|
| `spinner` | `"robot"` | Spinner while the agent works: preset name (`"classic"`/`"robot"`), frame array, or `{ refresh_rate = ms, frames = { … } }`. |
| `show_thinking` | `true` | Render thinking blocks. |
| `assistant_render` | `"grouped"` | Assistant message layout. `"grouped"` labels the assistant once per user turn and folds each run of consecutive thinking/tool calls into one `<Tab>`-expandable summary row (`2 bash, edit · 1 thought · 4s · 1 failed`), with failed calls followed by a per-file ledger of changed files pinned below it; its single-line pinned rows are width-fitted to the history column and re-fit on resize, and an expanded failed member shows its failure reason in the block footer only when the body does not already contain it. Runs span assistant-message boundaries within a turn and replay/resume groups them like live. `"classic"` keeps the flat waterfall, one label per assistant message and every block on its own rows. See [Usage → Grouped assistant rendering](usage.md#grouped-assistant-rendering). |
| `assistant_files_max` | `10` | Maximum per-file ledger rows a collapsed grouped run shows before the rest collapse into one `⋯ +N more files` row (width-fitted like every pinned row); `0` lists every file, and failed calls are never capped. See [Usage → Pinned rows](usage.md#pinned-rows). |
| `turn_separator` | `true` | Blank line between turns — pure whitespace, no drawn rule. |
| `turn_stats` | `true` | Append the run's generation speed (`· 58 tok/s`) to the turn's completion marker. |
| `user_message_align` | `"right"` | Alignment of user message blocks: `"right"` or `"left"`. |
| `user_message_max_width` | `0.75` | Box width cap: share of the history width (`<= 1`) or columns (`> 1`); `0` = no cap. |
| `user_message_min_width` | `24` | Column floor for that box; `0` lets the content decide. |
| `expand_startup_details` | `false` | Start the startup block (skills, extensions, announcements) expanded. |
| `timestamp_format` | `"%b %-d, %H:%M"` | `os.date` format for message timestamps — locale month, day and time, no year (`"%b %#d, %H:%M"` on Windows). The session file carries full timestamps. |
| `labels.<name>` | icons, see the example | Inline icons in the history. `labels.tool` is the fallback for tools without a built-in per-tool icon. |
| `labels.loop_message` | `"↻"` | Glyph in front of loop-submitted user messages and in the statusline `loop` component. |
| `labels.goal_message` | `"◎"` | Glyph in front of goal-turn messages in the history (UI-only `◎ Goal · turn <n>/<max>` tag, or `◎ Goal · turn <n>` without a budget) and in the statusline `goal` component. |
| `render.engine` | `"render-markdown"` | Markdown renderer: `"render-markdown"` (render-markdown.nvim) or `"builtin"` (treesitter + custom drawing). |

### Statusline

| Option | Default | What it does |
|---|---|---|
| `statusline.layout.left` | `context`, `attention`, `queue`, `goal`, `loop`, `compaction` | Left group. Entries are built-in component names, literal separators, or your own `fun(ctx): string`. The built-in components are `tokens`, `cache`, `cost`, `context`, `compaction`, `attention`, `loop`, `goal`, `model`, `thinking`, `spinner` and `queue`; `goal` shows the session's goal state (see [Usage → Goal](usage.md#goal)) and `loop` the loop summary (see [Usage → Loops](usage.md#loops)). |
| `statusline.layout.center` | `spinner` | Centered group; it gets placement priority over left and right. |
| `statusline.layout.right` | `model`, ` · `, `thinking` | Right group. The shipped layout renders model and thinking joined by a compact ` · ` separator (e.g. `deepseek-flash@cpa · max`). |
| `statusline.components.<name>.icon` | per component, see the example | Prefix icon; `false` hides it (`model` and `thinking` default to `false`). |
| `statusline.components.compaction.countdown` | `"near"` | Distance to pi's automatic compaction threshold: `false` = marker only, `true` = always, `"near"` = once the context reaches `near` percent of the threshold. |
| `statusline.components.compaction.near` | `80` | Percentage at which `countdown = "near"` starts showing the distance. |
| `statusline.components.context.warn` / `.error` | `70` / `90` | Percentage thresholds for the warning/error highlight. |
| `statusline.components.attention.counter` | `false` | Show the pending attention count next to the icon. |
| `statusline.components.attention.hidden_icon` | `󰆆` | Glyph used instead of `icon` when every pending request in the tab was minimized (an [`ask`](ask.md) closed with `q`) — the question bubble `:PiSessions` uses for a session blocked on an ask. `counter` and `icon = false` ignore it. |
| `statusline.components.model.provider` | `"ambiguous"` | Provider suffix: `"ambiguous"` (default; ambiguity detection attaches `@<alias>` when several providers serve the id, or `@<alias>:<host>` for endpoint ambiguity), `"always"` (attaches `@<alias>` unconditionally; no host suffix), or `"never"` (bare id). The suffix is soft-dropped first on narrow windows. |
| `statusline.components.model.provider_aliases` | `{ cliproxyapi = "cpa" }` | Map of provider id → short suffix alias (e.g. `deepseek-flash@cpa`). An unmapped provider uses its full id; a colliding alias falls back to the full id. |
| `statusline.components.thinking.colored` | `true` | Colour the thinking level word per level (`PiThinkingOff` … `PiThinkingMax`, TokyoNight-derived palette) unless a level sets `hl`. |
| `statusline.components.thinking.levels.<level>` | lowercase words `off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` (see the example) | Per-level `icon`, `text` and optional `hl` override. |

### Diff review and history copy

| Option | Default | What it does |
|---|---|---|
| `diff.icons.note` | an icon, see the example | Icon/sign for diff review notes; `false` omits it. |
| `diff.context.base` | `nil` | Initial visible context around each hunk; `nil` follows the current `'diffopt'`. |
| `diff.context.step` | `5` | Lines added/removed per expand/shrink action. |
| `diff.keymap_hints` | `"dialog"` | `"dialog"`/`true` = compact hint plus a `?` keymap dialog, `"winbar"` = full inline hints, `false` = no hints and no help key. |
| `diff.keys.accept` | `<Leader>da` | Accept the pending change. |
| `diff.keys.reject` | `<Leader>dr` | Reject the pending change. |
| `diff.keys.edit_note` | `<Leader>dn` | Add or edit a note for the pending change. |
| `diff.keys.delete_note` | `<Leader>dx` | Delete the note. |
| `diff.keys.list_notes` | `<Leader>dN` | List the session's notes. |
| `diff.keys.expand_context` | `<Leader>de` | Show more context around the hunks. |
| `diff.keys.shrink_context` | `<Leader>ds` | Show less context. |

More on the pieces themselves: [Interface](ui.md).

## Keymaps (rarely changes)

| Option | Default | What it does |
|---|---|---|
| `keymaps.global` | `true` | Register the global entry points when `setup()` runs. `false` disables all of them. |
| `keymaps.toggle` | `<leader>ap` | Open the agent in the side layout and focus the prompt. |
| `keymaps.new_tab` | `<leader>aP` | `:PiNewTab` — start a session in a new tab. |
| `keymaps.model` | `<leader>am` | `:PiSelectModel` — pick from the configured/backend list. |
| `keymaps.model_all` | `<leader>aM` | `:PiSelectModelAll` — pick from every available model. |
| `keymaps.sessions` | `<leader>as` | `:PiSessions` — open the session list. |
| `keymaps.resume` | `<leader>ar` | `:PiResume` — resume a previous session of this project. |
| `keymaps.tree` | `<leader>at` | `:PiTree` — view the current session's conversation tree. |
| `keymaps.tasks` | `false` | `:PiTasks` — the background-task panel is opt-in; set a key to bind it. |
| `copy.key` | `"gy"` | Copy the message or block under the cursor as source text. `false` binds nothing. |

A single entry set to `false` binds nothing; mapping descriptions are prefixed `π: `. π² deliberately remaps no `<C-g>` cluster — the recipe for binding your own keys is in [Keymaps](keymaps.md).

Keys that belong to one surface live inside that surface's table rather than here: `diff.keys` (see [Interface](#interface-rarely-changes)), `dialog.keys.confirm` / `.cancel`, `ask.keys`, `prompt.keys.cycle_thinking`, `zen.keys`. They all accept **key specs** — a string, `{ key, modes = … }`, or a list of those. See [Keymaps → Key specs](keymaps.md#key-specs).

## Behaviour (rarely changes)

| Option | Default | What it does |
|---|---|---|
| `attention.auto_open_on_prompt_focus` | `true` | Auto-open the next pending attention request when the current tab's prompt is refocused and empty. A blocking `ask` ignores the gate. `false` leaves them for `:PiAttention`. |
| `attention.notify_on_completion` | `true` | Notify when the agent finishes a turn, unless history is being replayed or you are already looking at that chat / `:PiSessions`. |
| `terminal_status.enabled` | `true` | Report attention and agent run state to the host terminal with OSC 7501 (Program Status Protocol). Unsupported terminals ignore it. |
| `terminal_status.app` | `"pi"` | Program identifier sent as `app=` in every state report; the `clear` report carries only `state=clear`. |
| `terminal_status.tmux` | `true` | Inside tmux, set the `@pi_status` / `@pi_kind` / `@pi_msg` / `@pi_app` pane options and pass reports to the outer terminal through tmux passthrough. |
| `terminal_status.wezterm` | `true` | Inside WezTerm, also emit OSC 1337 `SetUserVar` (`pi_status`, `pi_kind`, `pi_msg`). |
| `reload.mode` | `"silent"` | Open buffers when pi modifies their file: `"silent"` reloads unmodified buffers and skips modified ones, `"notify"` also lists them, `false` never touches a buffer. |
| `quickfix.grep` | `true` | Fill the quickfix list from grep results (`path:line[:col]: text`). |
| `quickfix.find` | `false` | Fill it from the find tool's file list. |
| `quickfix.glob` | `false` | Alias of `find` for older pi versions that named the tool `glob`. |
| `abort.enabled` | `true` | Double-`<Esc>` aborts the running agent (same as `:PiAbort`) or compaction (same as `:PiCompactAbort`). |
| `abort.timeout` | `1500` | Window in ms for the second `<Esc>`. |
| `abort.message` | `"Press <Esc> again to abort"` | Hint shown in the statusline center on the first `<Esc>`. |
| `tree.enabled` | `true` | Inject the bundled session-tree extension (`extensions/tree.ts`) for `:PiTree`. The extension also registers the backend `/tree` command, which is what `/` completion shows while it is on; the frontend's own `/tree` is the fallback completion entry when it is off. |
| `search_tools.enabled` | `true` | Inject the bundled search-tools extension: bash stops advertising grep/find and the model is pointed at the dedicated tools, whose output is capped. |
| `worktree.setup_cmd` | `nil` | Command run in a fresh checkout before its session starts (`string[]`, no shell, worktree root as cwd). A non-zero exit keeps the checkout but fails the creation. |
| `worktree.repo_setup` | `false` | Run the `[setup]` commands a repository declares in its own `.pi-worktrees.toml`. Off by default because a cloned repository is untrusted input. |
| `worktree.base_ref` | `"head"` | Base commit for new checkouts: `"head"` (the creating session's commit) or `"fresh"` (the remote default branch, `origin/HEAD`). |
| `worktree.snapshot_before_remove` | `true` | Snapshot the checkout's patch (untracked files included) before it is deleted; `false` makes the confirmation warn that the work is lost. |
| `worktree.lock` | `true` | `git worktree lock` every checkout π² creates, so a foreign `prune`/`remove` cannot delete it. |
| `worktree.retention.enabled` | `true` | Run the deferred cleanup sweep after a checkout is created. |
| `worktree.retention.max_count` | `25` | Keep the newest N π-managed checkouts per repository. |
| `worktree.retention.max_age_days` | `14` | Prune checkouts whose directory has not changed for this many days. |
| `worktree.retention.snapshot_days` | `30` | Keep a removed checkout's snapshots this many days. |
| `worktree.retention.sweep_locks` | `true` | Release stale π locks before pruning. |
| `subagent.enabled` | `true` | Inject the sub-session extension so the Agent can spawn and steer child sessions. |
| `subagent.max_children` | `5` | Max live child processes per parent lineage; the oldest settled child is closed to make room. |
| `subagent.report_mode` | `"last_message"` | The completion report uses the child's last assistant output. |
| `subagent.default_config` | `"inherit"` | Child model/thinking: `"inherit"` the parent's or `"default"`. |
| `subagent.max_batch_size` | `5` | Max items per `dispatch_subagents` batch. |
| `subagent.max_messages_per_run` | `5` | Max `message_subagent` instructions per child **per run**; a revive restarts the budget (`0` disables the cap). |
| `subagent.message_default_mode` | `"steer"` | Delivery point for `message_subagent` when the call omits `mode`: `"steer"` (after the child's current tool calls, before its next LLM call) or `"queue"` (once the child stops). |
| `subagent.batch_timeout_ms` | `300000` | Default `wait_subagents` timeout (5 min). |
| `subagent.batch_ttl_hours` | `24` | How long completed batch records are kept. |
| `subagent.reap_after_minutes` | `30` | Minutes a settled child idles before it is auto-closed (`0` disables event-driven reaping). |
| `subagent.reap_sweep_minutes` | `10` | Minutes between periodic idle sweeps (`0` disables the sweep). |
| `subagent.show_full_ids` | `false` | Show full UUIDs in sub-agent tool rows instead of a truncated suffix. |
| `subagent.worktree.setup` | `false` | Run `worktree.setup_cmd` in a freshly created child checkout. |
| `subagent.sessions_list.collapse_children` | `false` | Collapse sub-sessions under the parent row in `:PiSessions`. |
| `subagent.sessions_list.show_dormant` | `false` | Show closed children in `:PiSessions` (otherwise use `:PiSubSwitch`). |
| `subagent.sessions_list.show_completed` | `"unread"` | `"all"`, `"unread"` or `"none"` — `"unread"` hides agent workers and acknowledged completions. |
| `subagent.sessions_list.show_failed` | `"unread"` | Same, for failed children. |
| `subagent.viewer.width` / `.height` / `.border` | `0.7` / `0.75` / `"rounded"` | Sub-session viewer float size (share `< 1` or columns/lines `>= 1`) and border. |
| `subagent.viewer.statusline` | `true` | Statusline in the viewer's footer (context, model, thinking level) using the same compact `model@alias · level` wording and ` · ` item separators as the prompt statusline. |
| `subagent.viewer.worktree` | `true` | Show the checkout the viewed session ran in as a footer badge (linked worktrees only). |
| `subagent.viewer.todo.enabled` | `true` | Show the todo footer chunk and its `T` panel. |
| `subagent.viewer.todo.auto_open` | `false` | Auto-open that panel when todos first appear. |
| `subagent.viewer.todo.position` / `.height` / `.max_items` | `"below"` / `0.35` / `20` | Panel position inside the viewer, its share of the viewer height, and its item cap. |
| `loop.default_interval_ms` | `600000` | Default loop interval (10 minutes) when `/loop` omits one; intervals below 60000 ms are clamped to 60s. |
| `loop.max_consecutive_failures` | `3` | Consecutive failed loop turns before that loop pauses. |
| `loop.context` | `"reuse"` | Context mode for loop rounds: `"reuse"` (run in the session conversation) or `"fresh"` (each round creates a clean dedicated `loop_round` child session; see [Usage → Context modes](usage.md#context-modes)). An explicit `context=` overrides it. |
| `loop.keep_rounds` | `5` | How many recent fresh-round **manifest rows** to keep per loop under the session tree (default `5`); round session JSONL files stay on disk, and the round ledger, chat task cards, Loop Console and read-only round access are not trimmed by it. |
| `loop.cron.default_tz` | `nil` | IANA time zone used for `cron=`/`at=` loops when `tz=` is omitted; `nil` uses the local time zone. |
| `loop.cron.jitter_ms` | `0` | Maximum random delay added to cron occurrences in milliseconds; `0` disables jitter. |
| `loop.self_paced.min_interval_ms` | `60000` | Minimum delay in milliseconds for `pace=auto` loops (default 1 minute); marker and fallback delays are clamped to at least this value. |
| `loop.self_paced.max_interval_ms` | `3600000` | Maximum delay in milliseconds for `pace=auto` loops (default 1 hour); marker and fallback delays are clamped to at most this value. |
| `loop.console.width` / `.height` / `.border` | `0.85` / `0.8` / `"rounded"` | Loop Console float size and border: width/height are a fraction of the available editor area when `< 1`, or absolute columns/lines when `>= 1` (sized against the usable area with a minimum-size floor); `border` accepts a single style or a `string[]` border array (same semantics as `subagent.viewer.*`). |
| `goal.enabled` | `true` | Inject the bundled goal extension (`extensions/goal.ts`) into parent RPC processes. `false` disables the goal extension; the health check reports it as disabled. |
| `goal.default_turns` | `100` | Default turn budget when `/goal … --turns` is omitted (`0` = unlimited). |
| `goal.max_tokens` | `0` | Goal-wide budget on the accumulated tokens of the goal's own turns (input + output + cache read + cache write); hitting it pauses with `budget_exhausted` and `budget_hit = "tokens"` (`0` = unlimited). |
| `goal.max_cost` | `0` | Goal-wide budget in USD on the accumulated cost of the goal's own turns; may be fractional (`0` = unlimited; pauses with `budget_hit = "cost"`). |
| `goal.max_wall_ms` | `0` | Goal-wide budget in milliseconds on the accumulated **active** wall time — time spent while the goal is not paused or terminal, so a goal left paused overnight does not spend it (`0` = unlimited; pauses with `budget_hit = "wall"`). |
| `goal.no_progress_limit` | `3` | Pause with `no_progress` after this many consecutive `continue` verdicts with `progress = false` (`0` disables the guardrail). |
| `goal.evaluator.model` | `nil` | Evaluator model as `provider/modelId`; `nil` uses the current session's model. An unavailable configured model falls back to the session model with a warning. |
| `goal.evaluator.thinking_level` | `"low"` | Thinking level for the independent evaluator call. |
| `goal.evaluator_max_chars` | `20000` | Character cap on the evaluator prompt's goal brief + turn excerpt (assistant text and tool summary plus recent verdicts). |
| `goal.evaluator_timeout_ms` | `120000` | Deadline in milliseconds for one evaluator reply. On expiry the request is aborted and the attempt counts as a failed evaluation (retried once; two consecutive turn failures pause with `evaluator_error`). |
| `goal.verify_timeout_ms` | `120000` | Timeout in milliseconds for the `verify` command (`sh -c`, session cwd). |
| `goal.verify_max_output_bytes` | `8192` | Captured verify output bytes kept for feedback (the tail). A feedback budget, not a kill threshold: the command is not terminated for printing more. |
| `goal.stop_policy.command` | `""` | Optional `sh -c` command that can override the evaluator's verdict. It receives a JSON brief on stdin (`goal`, `verdict`, `plan_path` — the current goal's resolved plan file path in pi's session directory, or `null` for an ephemeral `--no-session` session with no plan file) and must print `{"verdict":"done|continue|blocked","reason?","evidence?","progress?"}`; a non-zero exit, timeout, empty or unparsable stdout is ignored (the evaluator's verdict stands) with one warning. A `continue` from the policy skips the verify gate. `""` (default) disables it. |
| `goal.stop_policy.timeout_ms` | `30000` | Kill deadline in milliseconds for one stop-policy run. |
| `goal.resume_policy` | `"recovered"` | What happens to an `active` goal found on a loaded branch (`/tree`, fork, clone, reopen): `"recovered"` pauses it with `paused(recovered)` and needs an explicit `/goal resume`; `"auto"` keeps it active and starts the next goal turn as soon as the session is idle. |
| `todo.enabled` | `true` | Inject the todo extension, giving the Agent the `todo_write` tool. |
| `todo.remind_after_turns` | `3` | Turns without a `todo_write` call before the stale-list reminder fires (`0` disables it). |
| `todo.max_items` | `20` | Item cap per list; exceeding it rejects the call. |
| `todo.panel.auto_open` | `true` | Open `:PiTodo` when the list becomes non-empty. |
| `todo.panel.open_with_chat` | `true` | Open it with the chat (it then keeps its empty state like a manual open). |
| `todo.panel.order` | `2` | Stacking order inside the side column — the plan sits above the tasks. |
| `todo.panel.height` | `0.5` | Share of the panel's column (`< 1`) or absolute lines (`>= 1`). |
| `todo.panel.position` | `"right"` | Side column; `"above"`/`"below"` stack it around the `:PiSessions` panel. |
| `todo.panel.width` | `0.2` | Column width when it owns the column: share of the editor width (`< 1`) or columns (`>= 1`). |
| `todo.panel.hide_when_empty` | `true` | Hide the panel while the list is empty. |
| `compaction.panel.mode` | `"float"` | Compaction timeline as `"float"` or in the tab's side column. |
| `compaction.panel.width` / `.height` | `100` / `22` | Float width in columns (column width in side mode) and height in rows. |
| `compaction.panel.order` | `4` | Stacking order inside the side column (no visual effect in float mode). |
| `compaction.extension.enabled` | `true` | Inject the bundled compaction extension into every pi process. |
| `compaction.extension.cleaner.enabled` | `true` | Bound pi's default summary input — no LLM involved. |
| `compaction.extension.cleaner.max_read` | `50` | Keep at most this many read paths (most recent first). |
| `compaction.extension.cleaner.max_modified` | `100` | Keep at most this many modified paths. |
| `compaction.extension.cleaner.drop_temp` | `true` | Drop OS temp dirs, sub-agent artifacts and editor run files. |
| `compaction.extension.cleaner.drop_build` | `true` | Drop build output, caches, lockfiles and dependency directories. |
| `compaction.extension.cleaner.strip_previous_lists` | `true` | Strip `<read-files>`/`<modified-files>` from `previousSummary` before the update prompt (pi appends them again). |
| `compaction.extension.checkpoint.enabled` | `false` | Opt in to taking over summary generation (pi's summarizer stays the default). |
| `compaction.extension.checkpoint.language` | `"auto"` | `"auto"` (conversation language), `"english"` or `"conversation"`. |
| `compaction.extension.checkpoint.max_words` | `1500` | Soft length target for the summary body (200…6000). |
| `compaction.extension.state.enabled` | `true` | Inject a compact `[pi2 state]` snapshot into the first request after a compaction. |
| `compaction.extension.state.max_tokens` | `1000` | Budget for that snapshot. |
| `compaction.extension.prune.enabled` | `false` | Opt in to replacing old tool results with pointers at a turn boundary. |
| `compaction.extension.prune.high_water` | `0.7` | Context fill at which pruning starts. |
| `compaction.extension.prune.min_turns` | `8` | Never prune inside the last N turns. |
| `compaction.extension.owner.detect` | `true` | Notice a third-party compaction extension taking over and say so once. |
| `title.enabled` | `true` | Give an unnamed session a display name (from the user message, or from the objective recorded by the session's earliest `pi2_goal_state` entry that carries one, when the session has no user message). |
| `title.max_chars` | `40` | Codepoint ceiling for a generated title; a backstop behind `max_width`. |
| `title.max_width` | `32` | Display-column ceiling: a CJK title gets ~16 characters, a Latin one all 32. |
| `title.lang` | `nil` | `nil` follows the conversation's language; or pin e.g. `"zh-CN"`. |
| `title.refine` | `true` | Refine the draft title once, when the run settles (`agent_settled`). |
| `title.refine_after_turns` | `2` | Do not refine before the session has this many turns; `0` = refine at the first settlement. |
| `title.avoid_siblings` | `12` | Recent titles of the same project, fed in as "do not reuse these"; `0` disables that hint. |
| `completion.icons` | `true` | Glyph before a `@`-mention label, in the completion popup and in the prompt label. Resolved through nvim-web-devicons, then mini.icons, then a built-in extension table. |
| `completion.compact_paths` | `true` | Label candidates with the shortest unique trailing path (`pi/init.lua`, detail `lua/`) instead of the full path; a directory keeps its trailing `/`. |
| `completion.dir_first` | `true` | A `@` query ending in `/` lists directories before files. |
| `completion.prompt_labels` | `true` | Draw a finished `@mention` in the prompt as glyph + compact label by concealing the path and inserting it inline, so the line closes up (needs `conceallevel=2`; the mention being edited, the buffer text, yanks and the sent message keep the real path). |
| `prompt.keys.cycle_thinking` | `<Tab>` | `KeySpecs` (default modes `n` and `i`) cycling the current model's thinking level in the prompt buffer; `false` disables the mapping. See [Keymaps → Key specs](keymaps.md#key-specs). |
| `prompt.history.enabled` | `true` | Record submissions and allow `<C-p>`/`<C-n>`, `<Up>`/`<Down>` recall. |
| `prompt.history.max` | `500` | Entries kept per workspace; oldest dropped first. |
| `prompt.draft.enabled` | `true` | Persist the unsent prompt and restore it once after a restart. |
| `prompt.paste_image` | `true` | When the clipboard holds an image, attach it instead of inserting text (requires img-clip.nvim). |
| `prompt.image_compress.enable` | `true` | Compress image attachments before sending. |
| `prompt.image_compress.max_dimension` | `1568` | Longest side in pixels; `0` = no resize. |
| `prompt.image_compress.quality` | `80` | jpeg/webp quality (PNG is lossless and ignores it). |
| `prompt.image_compress.format` | `"keep"` | `"keep"`, `"jpeg"`, `"png"` or `"webp"`. |
| `prompt.image_compress.tool` | `"auto"` | `"auto"` probes sips → magick → ffmpeg, or name one. |
| `prompt.image_compress.scope` | `"all"` | `"all"` also compresses dropped/attached files, `"clipboard"` only pastes. |
| `zen.width` | `nil` | Prompt width in zen mode; `nil` = `'textwidth'` if set, otherwise 80. |
| `zen.keys.toggle` | `nil` | Key to enter/leave zen mode. |
| `zen.keys.exit` | `nil` | Extra key(s) that only leave it. |
| `ask.enabled` | `true` | Give the model the `ask` tool; `false` hides it entirely (applies on the next turn). |
| `ask.max_questions` / `ask.max_options` | `4` / `4` | Upper bounds of a questionnaire and of each question's options. |
| `ask.allow_free_text` | `true` | Let an answer be typed instead of picked. |
| `ask.timeout_ms` | `nil` | `nil` waits forever; a number cancels the ask (the model is told no answers were given). |
| `ask.ui` | `"float"` | Only `"float"` is implemented. |
| `ask.keys.*` | see the example | Movement, select/toggle/clear, free text, submit and cancel keys of the questionnaire. |
| `verbs.use_defaults` | `true` | `true` appends your `verbs.pairs` to the built-in list, `false` replaces it. |
| `verbs.pairs` | 15 built-in pairs | `{ active, done }` status-message pairs, one picked at random per run. |
| `on_widget` | `nil` | `fun(widget): table\|nil` — render an extension widget inline in the history. Not called for `:startup` widgets. |
| `mention_providers` | `{}` | `name -> fun` or `{ fn, description, lang }` dynamic `@`-mention providers. |

A few of these need more than a table row:

- `loop` controls timed loops (see [Usage → Loops](usage.md#loops)): `default_interval_ms` is the interval used when `/loop` omits one (default 10 minutes), `max_consecutive_failures` pauses a loop after that many failed turns, `context` selects the per-round context mode (`"reuse"` default, or `"fresh"` to run each round in a clean dedicated `loop_round` child session — see [Usage → Context modes](usage.md#context-modes)), and `keep_rounds` (default `5`) keeps the most recent N fresh-round manifest rows per loop while all round JSONL session files remain on disk — it prunes only the session-tree rows, never the ledger behind the chat task cards, the [Loop Console](usage.md#the-loop-console) or read-only round access. Both are read from live configuration when a loop starts a round and validated then; invalid values fall back to the defaults (`"reuse"`, `5`), and an explicit `context=fresh|reuse` in the command or API overrides `loop.context`. `loop.cron` configures cron/at schedules: `default_tz` is the IANA time zone used when `tz=` is omitted (`nil` uses the local time zone) and `jitter_ms` (default `0`, off) adds a random delay of up to that many milliseconds to cron occurrences. `cron=`/`at=` cannot be combined with an interval or a leading duration (or with each other), and `tz=` requires `cron=` or `at=`. `loop.self_paced` configures `pace=auto` loops: `min_interval_ms` (default `60000`) and `max_interval_ms` (default `3600000`) bound the next-round delay chosen by the model's HTML marker; a missing, invalid or duplicate/non-trailing marker falls back to the loop's base `interval_ms` (defaulting to `loop.default_interval_ms` when no interval was given), clamped to the same `[min_interval_ms, max_interval_ms]` bounds, while a valid marker outside the bounds is clamped to them (both warn, deduplicated per loop state). The bounds are read from live configuration at settle time and validated then — invalid bounds such as `min_interval_ms > max_interval_ms` fall back to the defaults (`60000`/`3600000`); changing the config applies to the next settled round without restarting loops. `loop.panel` positions the Loops panel (`position`, `width`, `height`, `order` — default right column, 0.2 width, 0.35 height, order 1) and decides when it opens: `auto_open` opens it when the current tab's session gains a loop (closing an auto-opened panel when the last loop is removed unless focused), and `open_with_chat` (default false) opens it with the chat. The statusline `loop` component uses `labels.loop_message` (default `↻`) and is included in the default left layout after `queue`. Loops are session-scoped and persisted per session by default: each session's loop list is stored as a JSON file under `persist_dir` (default `stdpath("data")/pi/loops`) and restored when that session is reopened, including after a restart; `persist = false` disables all loop disk persistence. Persisted cron/at records keep their schedule fields (`cron`, optional `tz` and the next wall time) so the schedule survives a restart and missed occurrences are not replayed. Restored records are revalidated: paused loops stay paused, a saved running loop returns waiting, an overdue interval loop runs at most one catch-up round once the session is idle, future due times keep their remaining delay, and expired or `max_iterations`-reached loops are dropped. Closing a session/tab, stopping its RPC process or quitting preserves the record; stopping the last loop or replacing the conversation deletes it.

- `goal` controls session goals (see [Goal](goal.md)): `enabled` bundles `extensions/goal.ts` into parent RPC processes; `default_turns` is the budget when `--turns` is omitted; `max_tokens`, `max_cost` and `max_wall_ms` are goal-wide budgets on the goal's own turn spend (`0` = unlimited, `max_cost` may be fractional, wall time counts only the time the goal is active); `no_progress_limit` sets the consecutive no-progress guardrail (`0` disables); `evaluator.model` pins a `provider/modelId` (nil = session model, unavailable falls back with a warning) and `evaluator.thinking_level` defaults to `low`; `evaluator_max_chars` bounds the evaluator prompt excerpt and `evaluator_timeout_ms` bounds one evaluator reply; `verify_timeout_ms` and `verify_max_output_bytes` bound the verify command and the output kept for feedback; `stop_policy.command` / `stop_policy.timeout_ms` add an optional shell hook that can override the evaluator's verdict (its brief's `plan_path` is the goal's session-directory plan path, or `null` for ephemeral sessions), and `resume_policy` chooses whether an `active` goal found on a loaded branch is paused (`"recovered"`, default) or resumed automatically (`"auto"`). `goal.panel` positions the Goal panel (`position`, `width`, `height`, `order`, `auto_open`, `open_with_chat`). All goal options — including `enabled` — reach already-running processes through the runtime JSON file `PI_NVIM_GOAL_FILE`, re-read live on each use, so a live `setup()` change applies without respawning the session; an unreadable or corrupt runtime file reuses the last good config and otherwise fails closed (`enabled = false`, warned once), so a broken options file never resumes the loop on stale defaults. `enabled` additionally gates whether a newly spawned parent RPC process gets the extension injected, so re-enabling after disabling takes a fresh session. Invalid values fall back to the defaults.
- `completion.compact_paths` disambiguates level by level: two `init.lua` candidates become `pi/init.lua` and `ui/init.lua`, and only the pair that still collides grows another parent segment. `completion.prompt_labels` disambiguates against the mentions **of that prompt**, never the project file list, and the label is skipped while the cursor is inside the mention — so the mention you are editing always shows its real path. Neither key ever changes what is sent: the message, a yank of it and the transcript all carry the real path.
- `ask` configures the [ask tool](ask.md): the model blocks on up to `max_questions` questions with at most `max_options` options each. `ask.enabled` applies live — the extension re-reads the published options on every tool call, so `false` takes effect on the next turn and a questionnaire already on screen stays answerable; sub-sessions never get the tool. `ask.keys` is read when the float opens.
- `subagent.tools` narrows the tools a **child** sub-session may call, and is deliberately absent from the defaults: `nil` *is* the default — every child inherits every tool. Set it to a list of tool names (`{ "read", "grep", "find", "ls" }`) and each child spawned from then on runs with `pi --tools read,grep,find,ls`. That list **replaces** the child's whole tool selection rather than adding to it, so it must name every tool the child needs, and an empty array is rejected (`tools must list at least one tool; omit it to inherit every tool`) instead of meaning "no tools". MCP is the one exception to "the list is the whole switch": pi keeps MCP tools registered whatever the list says, but their default `codemode` exposure leaves them reachable only from `codemode` or `tool_search`, which the allowlist itself can filter away. A child whose list names neither is spawned with `--no-mcp`, so it connects no server and pi does not warn that its MCP tools are unreachable; name `codemode` / `tool_search` (`mcp__…`, patterns and `+`/`-` entries count too) to keep MCP in that child. A single `dispatch_subagents` spawn can override the setting per item, and the resolved allowlist is persisted per child — see [Sessions → Constraining a child's tools](sessions.md#constraining-a-childs-tools).
- The 15 built-in verb pairs: `rm -rf'ing /` · `Cooking spaghetti` · `Burning tokens` · `Shaving yaks` · `Racking up debt` · `Mining bitcoins` · `Stacking overflow` · `Deploying on Friday` (Saturdays only) · `Jiggling wiggling` · `Rewriting in Rust` · `Git blaming` · `Tail-recursing` · `Making no mistakes` · `Dangerously skipping permissions` · `Agently replacing you`.
- `terminal_status` reports one state record for the whole Neovim instance — `blocked`, `working`, `done`, `error`, `idle` or `clear` — to the terminal, and additionally to tmux (pane options, passthrough) and WezTerm (`SetUserVar`). No capability probe is sent, so a terminal that ignores OSC 7501 simply shows nothing. The mapping, the tmux/WezTerm snippets and the nested-`:terminal` exception are in [Attention → Terminal status](attention.md#terminal-status-osc-7501).
- `worktree` runs each worktree session's pi process in a linked checkout under `<repo>/.worktrees/<name>` (detached HEAD); the retention sweep runs after a create, never at startup, and only touches checkouts carrying π's own `<git dir>/pi2-worktree.json` metadata. See [Worktrees](worktrees.md).

Behaviour of a running session is also covered by [Usage](usage.md) (turns, attention, compaction timeline, todo list), [Sessions](sessions.md) (session list, sub-sessions, titles), [Diff review](diff-review.md), [Attention](attention.md), [Extensions](extensions.md) and [Worktrees](worktrees.md).

## Models & providers (changes with your engine setup)

| Option | Default | What it does |
|---|---|---|
| `cli.bin` | `"pi"` | The `pi` executable to run. |
| `cli.args` | `{}` | Extra args, inserted before `--mode rpc`; conflicting ones (`--mode`, `--print`, `--help`, …) are dropped with a one-time warning. |
| `rpc.map_command` | `nil` | `fun(cmd, ctx): cmd\|nil` — rewrite an outgoing RPC command (protocol adapters). |
| `rpc.map_event` | `nil` | `fun(msg, ctx): msg\|nil` — rewrite an incoming RPC event. |
| `debug` | `false` | Write RPC debug logs to `stdpath("log")/pi/<session>/rpc.log`. |
| `agent_dir` | `nil` | Agent directory used for session lookup; `nil` = `$PI_CODING_AGENT_DIR` or `~/.pi/agent`. |

### Startup

| Option | Default | What it does |
|---|---|---|
| `startup.prewarm` | `"vim_enter"` | When to spawn the warm `pi` backend: `"vim_enter"` spawns one for the current tab right after startup so the first session adopts it instead of paying the boot on the keypress; `"on_first_open"` spawns nothing ahead of time (the boot happens when a session opens, as it did before); `"off"` disables prewarming. An unknown value falls back to the default. |
| `startup.prewarm_delay_ms` | `0` | Milliseconds to wait after `VimEnter` before spawning the warm process. The spawn is already deferred one event-loop tick; raise it to let a heavy `init.lua` settle first. Negative values are treated as `0`. |

Prewarming can only happen **before** the keypress, so it needs the plugin to be loaded before the key: with the recommended lazy `keys` install `pi.setup()` runs *inside* the first `<leader>ap`, `VimEnter` is already gone and the first open still boots its own backend (it just no longer blocks the UI — the prompt is usable at ~80–170 ms). Install with `event = "VeryLazy"` (or `lazy = false`) instead and the first open adopts the warm process: measured keypress → backend ready 1.9–4.0 s → **60–80 ms**. Loading the plugin at startup costs ~20 ms there (`require` chain ~11 ms + `setup()` ~10 ms) plus the background boot.

A warm process is plain (`pi --mode rpc`, the current cwd, no extra args) and is adopted only by a session opened in the **same tab** with the **same cwd**; child sessions, tool allowlists, `--fork`/`--session` args and worktrees always cold-start, because their command line or environment differs. Spawning it starts no turn and writes no session file, so prewarming never adds an empty row to your history. An unadopted process is stopped after two minutes or at `VimLeavePre`; measure the effect with `make bench`.
| `models.cycle` | `nil` | Models walked by `:PiCycleModel` and the model picker; `nil` = the engine's own scope. |
| `models.default` | `nil` | Model applied to new sessions: `"provider/modelId"` or a bare model id. |
| `models.thinking` | `nil` | Thinking level applied to new sessions: `"off"`, `"minimal"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`. |
| `vision.model` | unset (off) | Vision-capable model that describes attached images when the main model cannot see them. |
| `vision.status_message` | `"Describing images…"` | Statusline text while a description is generated; `%s` expands to the vision model id. |
| `background_tasks.wake_on_completion` | `"never"` | May a completion buy a turn: `"never"`, `"budgeted"`, `"failure"`, `"always"`. |
| `background_tasks.wake_budget` | `2` | Paid turns per user prompt under `"budgeted"`/`"failure"` (0…10). |
| `background_tasks.wake_cache_window_ms` | `300000` | Hold a paid turn when the last request is older than this (`0` disables the window). |

`models` is the Vim-style way to pin a model: what you write here is sent to the session at startup, so you do not edit `~/.pi/agent/settings.json` by hand. A bare string or an array (`models = { "a", "b" }`) is read as `cycle`. The engine side — provider authentication, `enabledModels`, `~/.pi/agent/*.json` — changes between pi releases; see [Models & providers](models.md).

### CLI args and version gating

`cli.args` is passed straight through to the `pi` invocation (inserted before the injected `--extension` flags and `--mode rpc`). There is no separate config key per flag — anything pi accepts can go in `cli.args`, e.g. `args = { "--no-mcp" }`.

Some flags only exist on newer pi versions, and passing an unknown flag makes pi exit immediately with an "unknown option" error. When `cli.args` contains such a flag, π² probes `pi --version` **lazily** (only once, and only when a gated flag is actually present) and strips the flag with a one-time warning if the binary is too old:

| Flag / syntax | Minimum pi |
|---|---|
| `--no-mcp` | 1.0.4 |
| `--tools` with wildcard (`*`) patterns | 1.0.4 |
| `--tools` with `+name` / `-name` entries | 1.1.0 |

If the version cannot be determined (binary missing, non-zero exit, unparseable output), the flag is passed through unchanged and a one-time warning explains that the version could not be verified.

`--provider` requires `--model` on pi ≥ 1.0.0; older versions ignore `--provider` silently, newer ones reject the combination outright. When `cli.args` sets `--provider` (either `--provider value` or `--provider=value`) without a matching `--model`, π² emits a one-time warning.

### Project trust

π² drives pi in RPC mode, so pi's interactive project-trust prompt never appears and no trust decision is saved. That means project-local settings, resources, packages, extensions and project `.agents/skills` are not loaded.

To trust project-local pi files in these sessions, either pass pi's trust flag through `cli.args` (`args = { "--approve" }`) or set the global pi default in `~/.pi/agent/settings.json`:

```json
{
  "defaultProjectTrust": "always"
}
```

## Volatile options

These options describe your engine and provider setup, not π², so they change with the pi version you have installed:

- `cli.args`, `rpc.map_command`, `rpc.map_event`, `agent_dir` — how the engine is invoked and where its sessions live. Flags come and go between pi releases; see [CLI args and version gating](#cli-args-and-version-gating).
- `models.cycle`, `models.default`, `models.thinking` — model ids and thinking levels exist only as long as your provider serves them.
- `vision.model`, `title.model` — pinned model ids for the vision fallback and auto-titles.
- `compaction.extension.checkpoint.model`, `compaction.extension.checkpoint.thinking_level` — which model writes the summary.
- `background_tasks.*` — completion-wake policy, tied to the provider's prompt-cache lifetime.
- `subagent.default_config` — whether children inherit the parent's model or take the engine default.

Expect to edit these after a pi upgrade or when you add a provider. The engine-side setup (authentication, `enabledModels`, `~/.pi/agent/*.json`, the model picker) is documented in [Models & providers](models.md).

## See also

- [Interface](ui.md) — layouts, panels, statusline components, tool blocks.
- [Keymaps](keymaps.md) — every key, key specs, and how to bind your own.
- [Models & providers](models.md) — the volatile side: models, thinking levels, provider setup.
- [Usage](usage.md) — turns, attention, compaction, todo list, background tasks, loops.
- [Sessions](sessions.md) — session list, sub-sessions, auto titles.
- [Diff review](diff-review.md) — the pre-execution review surface.
- [Attention](attention.md) — how pending requests are queued and opened.
- [Extensions](extensions.md) — the bundled extensions and how config reaches them.
- [Worktrees](worktrees.md) — worktree isolation, locking, retention.
- [Troubleshooting](troubleshooting.md) — when an option seems to do nothing.
