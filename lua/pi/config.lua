---@class pi.PanelOpts
---@field title string
---@field bash_title? string Title shown when the prompt is in bash mode (prompt panel only, default: "bash")
---@field name? fun(tab: pi.TabId): string

---@class pi.Panels
---@field history pi.PanelOpts
---@field prompt pi.PanelOpts
---@field attachments pi.PanelOpts

---@class pi.SidePanelOpts
---@field winbar boolean

---@class pi.SidePanels
---@field history pi.SidePanelOpts
---@field prompt pi.SidePanelOpts
---@field attachments pi.SidePanelOpts

---@class pi.SideLayout
---@field position "left"|"right" Split-mode side: the edge the chat column is carved out of (ignored in full-tab mode, where the chat column is the middle of the tab; default "left")
---@field width number Chat column width in split mode: columns (>= 1) or a fraction of the editor width (< 1, default 0.55 — the default leaves ~5% for separators and winbars on a narrow screen; ignored in full-tab mode, where the chat column absorbs the space the side columns leave)
---@field full_tab? "auto"|"always"|"never" Tab takeover: "always" (default) borrows the tab's single window so the agent owns the tab and the code view comes back when the agent hides; "auto" only takes over an unnamed, unmodified single window (a `:tabnew` window or a plugin start screen); "never" keeps the historical split layout
---@field panels pi.SidePanels

---@class pi.FloatLayout
---@field width number width in columns (>=1) or fraction of screen (<1, default: 120)
---@field height number height in lines (>=1) or fraction of screen (<1, default: 0.85)
---@field border string|string[]
---@field win? vim.api.keyset.win_config Extra options passed to nvim_open_win

---@alias pi.LayoutMode "side"|"float"

---@class pi.LayoutConfig
---@field default pi.LayoutMode|fun(): pi.LayoutMode
---@field side pi.SideLayout|fun(): pi.SideLayout
---@field float pi.FloatLayout|fun(): pi.FloatLayout

---@class pi.ZenKeys
---@field toggle? pi.KeySpecs Key(s) to enter/exit zen mode
---@field exit? pi.KeySpecs Additional key(s) that only exit zen mode

---@class pi.ZenConfig
---@field width? integer Prompt width in columns (default: textwidth if set, otherwise 80)
---@field keys pi.ZenKeys

---@class pi.PromptHistoryConfig
---@field enabled? boolean Record submitted prompts and allow recalling them (default: true)
---@field max? integer Maximum number of entries kept per workspace (oldest dropped, default: 500)

---@class pi.PromptKeysConfig
---@field cycle_thinking? pi.KeySpecs|false Key(s) that cycle the current model's thinking level in the prompt buffer, bound in insert and normal mode; default "<Tab>"; false binds nothing

---@class pi.PromptConfig
---@field history pi.PromptHistoryConfig
---@field draft pi.PromptDraftConfig
---@field keys pi.PromptKeysConfig
---@field paste_image? boolean Intercept paste in the prompt: when the clipboard holds an image, attach it instead of inserting text (default: true, requires img-clip.nvim)
---@field image_compress pi.ImageCompressConfig

---@class pi.ImageCompressConfig
---@field enable? boolean Compress image attachments before sending (default: true; silently falls back to the original when no tool is available)
---@field max_dimension? integer Longest side in pixels; images larger than this are downscaled (default: 1568, 0 = no resize)
---@field quality? integer jpeg/webp quality 0-100 (default: 80; PNG is lossless and ignores this)
---@field format? "keep"|"jpeg"|"png"|"webp" Output format (default: "keep"; "webp" degrades to "keep" when only sips is available)
---@field tool? "auto"|"sips"|"magick"|"ffmpeg" Compression tool (default: "auto", probes sips → magick → ffmpeg)
---@field scope? "clipboard"|"all" Which attachments to compress: only clipboard pastes, or also dropped/attached files (default: "all")

---@class pi.PromptDraftConfig
---@field enabled? boolean Persist the unsent prompt and restore it once after a restart (default: true)

--- Completion rendering for `@` mentions: the popup and the prompt overlay.
---@class pi.CompletionConfig
---@field icons? boolean Glyph before the label, in the completion popup and in the prompt overlay (default: true)
---@field compact_paths? boolean Basename plus level-by-level parent disambiguation instead of the full path (default: true)
---@field dir_first? boolean A query ending in "/" lists matching directories before files (default: true)
---@field prompt_labels? boolean Render `@mentions` in the prompt buffer with the compact label (overlay; the buffer text keeps the full path, default: true)

---@class pi.CopyConfig
---@field key pi.KeySpecs|false Key(s) that copy the message or block under the cursor as source text in the history buffer (default: "gy"). Bound in normal mode (a `[count]` copies that many consecutive messages) and in visual mode (the selected range, like `:PiCopy`). Set `false` to bind nothing and drive the copy from `:PiCopy` or your own mapping of `pi` chat API only.

---@class pi.RenderConfig
---@field engine? string Markdown renderer for the chat history: "render-markdown" (default, requires render-markdown.nvim) or "builtin" (treesitter + custom extmarks)

---@class pi.DiffKeys
---@field accept pi.KeySpecs
---@field reject pi.KeySpecs
---@field edit_note pi.KeySpecs
---@field delete_note pi.KeySpecs
---@field list_notes pi.KeySpecs
---@field expand_context pi.KeySpecs
---@field shrink_context pi.KeySpecs

---@class pi.DiffContextConfig
---@field base? integer
---@field step integer

---@class pi.DiffIcons
---@field note string|false Icon/sign used for diff review notes. Set false to omit the icon/sign.

---@class pi.DiffConfig
---@field icons pi.DiffIcons
---@field context pi.DiffContextConfig
---@field keymap_hints? "dialog"|"winbar"|boolean
---@field keys pi.DiffKeys

---@alias pi.SpinnerPreset "classic"|"robot"

---@alias pi.VerbPair [string, string] [0]=active (e.g. "Cooking"), [1]=done (e.g. "Cooked")

---@class pi.VerbsConfig
---@field use_defaults? boolean When true (default), user pairs are appended to the built-in list; when false, they replace it
---@field pairs? pi.VerbPair[] Verb pairs

---@class pi.Labels
---@field user_message string
---@field agent_response string
---@field system_error string
---@field tool string
---@field tool_success string
---@field tool_failure string
---@field steer_message string
---@field follow_up_message string
---@field vision_pending string
---@field thinking string
---@field compaction string
---@field loop_message string
---@field goal_message string
---@field attachment string
---@field attachments string
---@field error string

---@alias pi.StatusLineItem string|pi.StatusLineComponentFn

---@alias pi.StatusLineBuiltinName
---| "tokens"
---| "cache"
---| "cost"
---| "compaction"
---| "context"
---| "attention"
---| "model"
---| "thinking"
---| "queue"
---| "loop"
---| "goal"
---| "spinner"

---@class pi.StatusLineLayout
---@field left pi.StatusLineItem[] Built-in names, literal separators, or custom components
---@field center? pi.StatusLineItem[] Built-in names, literal separators, or custom components
---@field right pi.StatusLineItem[] Built-in names, literal separators, or custom components

---@class pi.StatusLineComponentConfig
---@field icon? string|false Prefix icon rendered before the component text. Use false to disable.

---@class pi.StatusLineContextConfig
---@field icon? string|false Prefix icon rendered before the component text. Use false to disable.
---@field warn? number Percentage threshold for warning highlight (default 70)
---@field error? number Percentage threshold for error highlight (default 90)

---@class pi.StatusLineCompactionConfig The auto-compaction marker, optionally followed by the distance to pi's automatic compaction threshold
---@field icon? string|false Prefix icon rendered before the marker. Use false to disable.
---@field countdown? boolean|"near" Append the distance to pi's automatic compaction threshold ("󰏗 37k"), resolved from the effective pi settings: false = marker only, true = always, "near" (default) = only once the context reaches `near` percent of the threshold. Unusable settings still show "!" (keep ≥ budget) or "?" (invalid value).
---@field near? number Percentage of the auto-compaction threshold at which `countdown = "near"` starts showing the distance (default 80)

---@class pi.StatusLineCostConfig
---@field icon? string|false Prefix icon rendered before the component text. Use false to disable.
---@field warn? number Optional cost threshold for warning highlight
---@field error? number Optional cost threshold for error highlight

---@class pi.StatusLineAttentionConfig
---@field icon? string|false Prefix icon rendered before the component text. Use false to disable.
---@field counter? boolean Show the pending attention count next to the icon.
---@field hidden_icon? string Glyph used instead of `icon` when every pending request in the tab was minimized (an `ask` hidden with `q` / `:PiAttention` reopens it) — the same question bubble the sessions row uses (default "󰆆"). Ignored by `counter` and `icon = false`.

---@class pi.StatusLineModelConfig
---@field icon? string|false Prefix icon rendered before the component text. Use false to disable.
---@field provider? "never"|"ambiguous"|"always" Show the provider alongside the model id: "never" hides it, "ambiguous" (default) shows it only when the same model id exists under several providers/endpoints, "always" shows it unconditionally
---@field provider_aliases? table<string, string> Short provider labels used in the `@alias` suffix (e.g. `{ cliproxyapi = "cpa" }`). Unmapped providers fall back to their full id

---@class pi.StatusLineThinkingLevelConfig
---@field icon? string Icon displayed for this level.
---@field text? string Text or abbreviation displayed after the icon (empty string for icon-only).
---@field hl? string Highlight group for this level (overrides the default level color).

---@class pi.StatusLineThinkingConfig
---@field icon? string|false Default/fallback prefix icon. Use false to disable (default false).
---@field colored? boolean Colorize thinking indicator per level (default true).
---@field levels? table<string, pi.StatusLineThinkingLevelConfig> Level-specific icon/text/hl mappings (defaults are the lowercase level words).

---@class pi.StatusLineComponents
---@field tokens? pi.StatusLineComponentConfig
---@field cache? pi.StatusLineComponentConfig
---@field cost? pi.StatusLineCostConfig
---@field compaction? pi.StatusLineCompactionConfig
---@field context? pi.StatusLineContextConfig
---@field attention? pi.StatusLineAttentionConfig
---@field model? pi.StatusLineModelConfig
---@field thinking? pi.StatusLineThinkingConfig
---@field queue? pi.StatusLineComponentConfig

---@class pi.StatusLineConfig
---@field layout pi.StatusLineLayout
---@field components? pi.StatusLineComponents

---@class pi.UiAttentionConfig
---@field auto_open_on_prompt_focus boolean Automatically open the next pending attention request for the current tab when the prompt gains focus and has no draft.
---@field notify_on_completion boolean Show an info notification when the agent finishes a turn, unless history is being replayed or the user is already looking at this chat / :PiSessions.

---@class pi.TerminalStatusConfig
---@field enabled boolean Report agent/attention state to the terminal with OSC 7501 (Program Status Protocol). Unsupported terminals ignore the sequences. Default true.
---@field app string Program identifier sent as `app=` in every non-clear report (a clear report is just `state=clear`) (allowed `[A-Za-z0-9_.+-]{1,32}`, default "pi").
---@field tmux boolean Inside tmux: expose the status as pane options (`@pi_status`, `@pi_kind`, `@pi_msg`, `@pi_app`) for tmux formats, and pass reports through to the outer terminal with tmux passthrough (requires `allow-passthrough on` for tmux < 3.9). Default true.
---@field wezterm boolean Inside WezTerm: also emit OSC 1337 `SetUserVar` values (`pi_status`, `pi_kind`, `pi_msg`) for a `user-var-changed` hook (WezTerm has no native OSC 7501 support yet). Default true.

---@class pi.ReloadConfig
---@field mode? "silent"|"notify"|false How to handle open buffers when pi modifies their file. "silent": reload unmodified buffers silently, skip modified ones. "notify": same as silent but also show a notification listing reloaded and skipped files. false: disabled. Default: "silent"

---@class pi.QuickfixConfig
---@field grep? boolean Fill the quickfix list from grep tool results (default: true)
---@field find? boolean Fill the quickfix list from find tool results (default: false)
---@field glob? boolean Alias of `find` for older pi versions that named the tool `glob` (default: false)

---@class pi.AbortConfig
---@field enabled? boolean Enable double-<Esc> to abort the running agent or a running compaction (default: true)
---@field timeout? integer Window in milliseconds for the second <Esc> to count (default: 1500)
---@field message? string Hint shown in the statusline center on the first <Esc> (default: "Press <Esc> again to abort")

---@class pi.TreeConfig
---@field enabled? boolean Enable :PiTree session-tree navigation (default: true). Injects the bundled pi extension (extensions/tree.ts) into every RPC process; requires a pi version whose extension API exposes ctx.navigateTree.

---@class pi.VisionConfig
---@field model? string Vision-capable model as "provider/modelId". When set, image attachments sent to a non-vision main model are described by this model first and the description replaces the images (fast-fail on any error; disabled when unset). Requires pi 0.81.0+ (see doc/usage.md#vision-fallback)
---@field status_message? string Statusline text shown while the description is being generated (default: "Describing images…"); may contain %s for the vision model id

---@class pi.TitleConfig
---@field enabled? boolean Inject the bundled auto-title extension and generate display names for unnamed sessions (default: true). The extension names a session in two phases — a draft after its first turn, then one refinement when the run settles — via pi.setSessionName(); user-set names (:PiSessionName) are never overwritten, including a rename that lands while a request is in flight. Requires pi 0.44.0+ (the settle-time refinement additionally needs pi 0.80.4+; below that only the draft runs — see doc/sessions.md#auto-session-titles)
---@field max_chars? integer Maximum length of a generated title in characters, truncated with an ellipsis when exceeded (default: 40); the code-point fall-back for `max_width`, kept because not every model obeys a column budget
---@field max_width? integer Maximum display width of a generated title in columns, truncated with an ellipsis when exceeded (default: 32). Measured in display columns rather than code points because a CJK character is two columns wide, so a 40-code-point cap silently allowed 80 columns — 67.9% of measured titles overflowed 24 columns despite respecting `max_chars`
---@field lang? string|nil Language of generated titles (e.g. "zh-CN", "en"). When nil, the title language follows the conversation (default: nil)
---@field model? string Model used for title generation as "provider/modelId". When unset the session's own model is used (default: nil); the pinned model is a fall-back to the session model if it cannot be resolved
---@field refine? boolean Re-generate the title once when the agent settles, so a session first named from its opening message ends up named for what it became (default: true). The first turn is the wrong moment to look at: 28.5% of turn-0 assistant messages carry no text at all, and most of the rest are "I'll start by…" — the summary only exists many turns later. Only auto-generated names are ever re-generated (a :PiSessionName rename is final), and only once per session — no frontend in this field re-titles every turn
---@field refine_after_turns? integer Minimum number of completed turns before that settle-time refinement may run (default: 2); sessions that end earlier keep their first draft rather than pay for a second model call
---@field avoid_siblings? integer Number of already-used titles from the same project handed to the model as names to avoid, so a new title is steered away from the neighbours (default: 12); 0 disables it. Near-duplicate clusters inside one project covered 7.7% of measured titles, which makes the session list hard to scan; the count is a read budget, not a retention policy

---@class pi.SearchToolsConfig
---@field enabled boolean Inject the bundled search-tools extension: search discipline in the system prompt plus a bash description that stops advertising grep/find (default: true)

---@class pi.TodoPanelConfig
---@field auto_open? boolean Open the todo side panel automatically when a session has unfinished items (default true)
---@field open_with_chat? boolean Open the panel together with the chat, so it is on screen the moment the session opens and survives a layout switch (default true). The panel then behaves like a manual open: it keeps the `no todos` placeholder instead of closing when the list empties
---@field height? number Stacked panel height: fraction of the shared column when < 1 (default 0.5, an even split), absolute lines when >= 1
---@field position? "left"|"right"|"above"|"below" Side column (left/right) the panel lives in (default "right"); the legacy "above"/"below" stack it around the :PiSessions panel instead
---@field width? number Column width when the panel opens a side column on its own: columns (>=1) or a fraction of the editor width (<1, default 0.2)
---@field order? number Stacking order inside the shared side column, lower sorts first (default 2, so the plan sits above the tasks panel)
---@field hide_when_empty? boolean Hide the panel while the todo list is empty (default true)

---@class pi.TodoConfig
---@field enabled? boolean Inject the bundled todo extension (todo_write tool + context reminders) into every RPC process (default true)
---@field remind_after_turns? integer Turns without a todo_write call before the extension reminds the model of an unfinished list; 0 disables the reminder (default 3)
---@field max_items? integer Maximum number of items per todo list; excess items are rejected so the model keeps the list focused (default 20)
---@field panel pi.TodoPanelConfig

---@class pi.SessionsListFloatConfig
---@field width? number Width in columns (>=1) or fraction of editor width (<1, default 0.5)
---@field height? number Height in lines (>=1) or fraction of editor height (<1, default 0.4)
---@field border? string|string[] Float border style (default "rounded")

---@class pi.SessionsListConfig
---@field mode? "follow"|"side"|"float" How the list window opens: "side" or "float" explicitly, or "follow" the current tab's chat layout (default "follow")
---@field auto_open? boolean Open the list together with the chat (default true)
---@field collapse_subsessions? boolean Collapse sub-sessions under parent rows by default (default false)
---@field position? "left"|"right"|"top"|"bottom" Window placement in the side layout (default "left")
---@field width? number Window width for left/right placement in the side layout: columns (>= 1) or a fraction of the editor width (< 1, default 0.2)
---@field order? number Stacking order inside the shared side column, lower sorts first (default 1)
---@field height? integer Window height for top/bottom placement in the side layout (default 12)
---@field float pi.SessionsListFloatConfig Float window sizing when the current tab uses the float layout
---@field confirm_close_child? boolean Ask before `x` on a sub-session row closes that child's RPC process (default true)
---@field confirm_close_session? boolean Ask before `x` on a session row closes its PiTab — process stopped and tabpage closed (default true)
---@field confirm_close_group? boolean Ask before `x` on a worktree group header closes every PiTab in that checkout (default true)

---@class pi.TasksPanelConfig
---@field mode "follow"|"side"|"float" How the panel opens: "side" or "float" explicitly, or "follow" the current tab's chat layout (default "follow")
---@field position "left"|"right"|"top"|"bottom" Side column (left/right) the panel lives in; "top"/"bottom" keep the legacy horizontal row (default "right")
---@field width number Window width for left/right placement in the side layout: columns (>= 1) or a fraction of the editor width (< 1, default 0.2)
---@field height integer Window height for top/bottom placement in the side layout (default 12)
---@field auto_open? boolean Open the tasks panel when a background task starts in the current tab (default true)
---@field open_with_chat? boolean Open the panel together with the chat, so it is on screen the moment the session opens and survives a layout switch (default true). The all-tasks-finished auto-close is disabled then: the panel belongs to the chat UI, not to one task
---@field order? number Stacking order inside the shared side column, lower sorts first (default 3)

---@class pi.LoopPanelConfig The Loops panel opened by `:PiLoop` (or automatically on loop start)
---@field position "left"|"right" Side column (left/right) the panel lives in (default "right")
---@field width number Column width when the panel opens a side column on its own: columns (>=1) or a fraction of the editor width (<1, default 0.2)
---@field height number Stacked panel height: fraction of the shared column when < 1 (default 0.35), absolute lines when >= 1
---@field order number Stacking order inside the shared side column, lower sorts first (default 1)
---@field auto_open boolean Open the panel when a loop starts in the current tab's session (default true)
---@field open_with_chat boolean Open the panel together with the chat and keep it through layout switches (default false)

---@class pi.LoopCronConfig
---@field default_tz? string IANA time zone used for cron/at loops when `tz=` is omitted (default nil: local timezone)
---@field jitter_ms integer Maximum random delay added to cron occurrences in milliseconds (default 0: off)

---@class pi.LoopSelfPacedConfig
---@field min_interval_ms integer Minimum delay for self-paced loops in milliseconds (default 60000 = 1 min)
---@field max_interval_ms integer Maximum delay for self-paced loops in milliseconds (default 3600000 = 1 h)

---@class pi.LoopConsoleConfig Loop Console float (`:PiLoop console`)
---@field width? number Width in columns (>=1) or fraction of editor width (<1, default 0.85)
---@field height? number Height in lines (>=1) or fraction of editor height (<1, default 0.8)
---@field border? string|string[] Float border style (default "rounded")

---@class pi.LoopConfig
---@field default_interval_ms integer Interval used when `/loop` omits one, in milliseconds (default 600000 = 10 min; values below 60000 clamp to 1 min)
---@field max_consecutive_failures integer Consecutive error settles before a loop pauses itself (default 3)
---@field context? "reuse"|"fresh" Per-round context mode: `"reuse"` runs in the session conversation, `"fresh"` runs each round in a clean dedicated `loop_round` child session (default `"reuse"`; invalid values fall back to `"reuse"`)
---@field keep_rounds? integer How many recent fresh-round manifest rows to keep per loop (default `5`; non-negative integer, invalid values fall back to `5`)
---@field persist? boolean Persist loops to disk per session file and restore them when the session is reopened (default: true)
---@field persist_dir? string Directory for per-session loop state (default nil: `stdpath("data")/pi/loops`)
---@field panel pi.LoopPanelConfig
---@field cron pi.LoopCronConfig Cron/at schedule options
---@field console pi.LoopConsoleConfig Loop Console float sizing and border
---@field self_paced pi.LoopSelfPacedConfig Delay bounds for `pace=auto` loops

---@class pi.GoalEvaluatorConfig
---@field model? string|nil Model reference for the independent goal evaluator (nil uses the session model)
---@field thinking_level? string Thinking level for the goal evaluator (default "low")

---@class pi.GoalPanelConfig The Goal panel opened by `:PiGoal` (or automatically on goal start)
---@field position "left"|"right" Side column (left/right) the panel lives in (default "right")
---@field width number Column width when the panel opens a side column on its own: columns (>=1) or a fraction of the editor width (<1, default 0.2)
---@field height number Stacked panel height: fraction of the shared column when < 1 (default 0.4), absolute lines when >= 1
---@field order number Stacking order inside the shared side column, lower sorts first (default 2)
---@field auto_open boolean Open the panel when a goal starts in the current tab's session (default true)
---@field open_with_chat boolean Open the panel together with the chat and keep it through layout switches (default false)

---@class pi.GoalConfig Session-scoped goal (`/goal`, `:PiGoal`)
---@field enabled? boolean Inject the bundled goal extension into parent RPC processes (default true)
---@field default_turns? integer Turns a goal may run when `--turns` is omitted (default 100; there is no hard upper bound, and `0` means no turn budget)
---@field max_tokens? integer Goal-wide budget on accumulated turn tokens (input + output + cache read + cache write); `0` = unlimited (default 0)
---@field max_cost? number Goal-wide budget in USD on accumulated turn cost; may be fractional, `0` = unlimited (default 0)
---@field max_wall_ms? integer Goal-wide budget on accumulated ACTIVE wall time in milliseconds (time spent while the goal is not paused or terminal); `0` = unlimited (default 0)
---@field no_progress_limit? integer Consecutive no-progress evaluator verdicts before the goal pauses (default 3; `0` disables the guard)
---@field evaluator? pi.GoalEvaluatorConfig Independent evaluator model/thinking settings
---@field evaluator_max_chars? integer Maximum transcript characters sent to the evaluator (default 20000)
---@field evaluator_timeout_ms? integer Timeout for one evaluator reply in milliseconds (default 120000); a timeout counts as a failed evaluation
---@field verify_timeout_ms? integer Timeout for the verification command in milliseconds (default 120000)
---@field verify_max_output_bytes? integer Maximum captured verification output bytes (default 8192)
---@field stop_policy? pi.GoalStopPolicyConfig Pluggable verdict override for goals
---@field resume_policy? "recovered"|"auto" What to do with an `active` goal found on a loaded branch: `recovered` pauses it (default), `auto` keeps it running
---@field panel? pi.GoalPanelConfig Goal panel geometry and auto-open policy

---@class pi.GoalStopPolicyConfig Pluggable goal verdict override: a `sh -c` command reading JSON on stdin
---@field command? string Shell command printing one JSON verdict; `""` disables the policy (default "")
---@field timeout_ms? integer Kill deadline for one policy run in milliseconds (default 30000)

---@class pi.CompactionCleanerConfig Bounded, deterministic file lists for pi's default compaction (no LLM)
---@field enabled? boolean Bound the file lists before pi summarises (default true)
---@field max_read? integer Keep at most this many read paths (default 50)
---@field max_modified? integer Keep at most this many modified paths (default 100)
---@field drop_temp? boolean Drop OS temp dirs, pi subagent artifacts and editor run files (default true)
---@field drop_build? boolean Drop build output, caches, lockfiles and dependency directories (default true)
---@field strip_previous_lists? boolean Strip `<read-files>` / `<modified-files>` from previousSummary before the update prompt (default true)

---@class pi.CompactionCheckpointConfig Take over summary generation with the bundled pi2-compaction extension (opt-in)
---@field enabled? boolean Generate the summary ourselves (default false: keep pi's native summariser and only clean its input)
---@field model? string Summary model as `provider/modelId` (default nil: the session model)
---@field thinking_level? string Summary thinking level (default nil: the session level)
---@field language? "auto"|"english"|"conversation" Summary language: body follows the conversation language, or always English (default "auto")
---@field max_words? integer Target summary length in words (default 1500, 200…6000)

---@class pi.CompactionStateConfig Inject a compact state snapshot after a compaction
---@field enabled? boolean Inject the `[pi2 state]` snapshot into the first request after a compaction (default true)
---@field max_tokens? integer Hard size budget for the snapshot (default 1000, 100…4000)

---@class pi.CompactionPruneConfig Replace old tool results with pointers at a turn boundary (opt-in)
---@field enabled? boolean Prune old tool results when the context passes the watermark (default false)
---@field high_water? number Context fraction that arms pruning (default 0.7, 0.3…0.95)
---@field min_turns? integer Keep the tool results of at least this many recent turns (default 8, 1…100)

---@class pi.CompactionOwnerConfig
---@field detect? boolean Detect a third-party compaction extension taking over and say so once (default true)

---@class pi.CompactionExtensionConfig The bundled pi2-compaction extension (extensions/compaction.ts)
---@field enabled? boolean Inject the extension into every pi process (default true)
---@field cleaner? pi.CompactionCleanerConfig
---@field checkpoint? pi.CompactionCheckpointConfig
---@field state? pi.CompactionStateConfig
---@field prune? pi.CompactionPruneConfig
---@field owner? pi.CompactionOwnerConfig

---@class pi.CompactionPanelConfig Timeline panel opened by `:PiCompactions`
---@field mode? "float"|"side" Open as a float or in the tab's side column (default "float")
---@field width? integer Window width in columns (float) or side width (default 100 / 50)
---@field height? integer Window height in rows (default 22)
---@field order? number Stacking order inside the shared side column, lower sorts first (default 4)

---@class pi.CompactionConfig Compaction observability and the bundled compaction extensions
---@field panel? pi.CompactionPanelConfig :PiCompactions timeline panel
---@field extension? pi.CompactionExtensionConfig The bundled pi2-compaction extension

---@class pi.BackgroundTasksConfig
---@field wake_on_idle? "always"|"budgeted"|"never" Deprecated alias for `wake_on_completion`, read only when the new key is absent
---@field wake_on_completion? "never"|"budgeted"|"failure"|"always" May a completion buy a provider request? "never" (default) delivers it on a later turn without starting one; "budgeted" allows `wake_budget` paid turns per user prompt; "failure" only when the burst contains a non-zero exit, a signal, a spawn error or an unknown exit; "always" buys one on every completion (the pre-policy behaviour). A completion that rides a turn with natural tool work is always free. The old `wake_on_idle` key is still read as a fallback (see doc/extensions.md#the-completion-wake-gate)
---@field wake_budget? integer Paid turns allowed per user prompt under "budgeted" and "failure" (default 2, 0…10). Replenished by the next user input, not by a clock
---@field wake_cache_window_ms? integer How old the last request may be before a paid turn is held instead of spent: a wake past the prompt-cache lifetime re-reads the whole conversation at full input price (default 300000 = the 5-minute cache TTL; 0 disables the window)

---@class pi.DiffReviewListConfig
---@field position? "left"|"right" Side window placement (default "left")
---@field width? integer Side window width in columns (default 30)

---@class pi.DiffReviewConfig
---@field width? number Width in columns (>=1) or fraction of editor width (<1, default 0.8)
---@field height? number Height in lines (>=1) or fraction of editor height (<1, default 0.8)
---@field border? string|string[] Float border style (default "rounded")
---@field list pi.DiffReviewListConfig Side file-list window

---@class pi.WorktreeRetentionConfig
---@field enabled? boolean Run the deferred retention sweep after a checkout is created (default true)
---@field max_count? integer Keep this many most recent pi-managed checkouts per repository (default 25)
---@field max_age_days? number Remove pi-managed checkouts whose checkout directory (its top-level mtime, so an edit deep inside may not count) has not changed for this many days (default 14)
---@field snapshot_days? number Keep snapshots of removed checkouts this many days (default 30)
---@field sweep_locks? boolean Release stale pi locks before pruning (default true)

---@class pi.WorktreeConfig
---@field setup_cmd? string[] Command run inside a freshly created worktree before the creation callback fires. Executed directly (no shell) with the worktree root as cwd; a non-zero exit keeps the worktree in place and fails the creation. The command sees `PI_ROOT_WORKTREE_PATH` (the repository's main checkout) and `PI_WORKTREE_PATH` (the new checkout).
---@field repo_setup? boolean Run the `setup` commands a repository declares in its `.pi-worktrees.toml` (default false). Off by default because a cloned repository is untrusted input: its commands would otherwise run on checkout. See `doc/worktrees.md#repository-configuration`.
---@field base_ref? "head"|"fresh" Base commit new worktrees start from *unless* the repository's `.pi-worktrees.toml` declares one: `"head"` (default) detaches at the checkout the creating session runs in, `"fresh"` at the repository's remote default branch (`origin/HEAD`, re-fetched at most once per 24h with a 5s cap, falling back to the cached ref then local `HEAD`). A `create.base` on a sub-agent dispatch item overrides it per item.
---@field snapshot_before_remove? boolean Write a patch snapshot before removing a worktree (`Worktree.remove`, `pi.worktree_remove`) (default true)
---@field lock? boolean Take a `git worktree lock` on every checkout we create and release it when the checkout is removed (default true). Prevents an external `git worktree prune` / `remove` from deleting a checkout an agent is still working in.
---@field retention? pi.WorktreeRetentionConfig

---@class pi.DialogKeys
---@field confirm? pi.KeySpecs
---@field cancel? pi.KeySpecs

--- Global entry points registered by `setup()`. `false` on an entry disables
--- that mapping; `global = false` disables the whole block (bind `:Pi*`
--- commands or `require("pi")` calls yourself instead).
---@class pi.KeymapsConfig
---@field global? boolean Register the global entry points at setup() time (default: true)
---@field toggle? string|false Open the agent in the side layout and focus the prompt; false disables (default: "<leader>ap")
---@field new_tab? string|false Open a session in a new tab (default: "<leader>aP")
---@field model? string|false Select a model from the configured/backend list (default: "<leader>am")
---@field model_all? string|false Select from every available model (default: "<leader>aM")
---@field sessions? string|false Open the session list (default: "<leader>as")
---@field resume? string|false Resume a previous session (default: "<leader>ar")
---@field tree? string|false View the current session's conversation tree (default: "<leader>at")
---@field tasks? string|false Open the background-task panel (default: false — opt-in)

--- A preferred model entry for cycling/selection.
--- String: exact model ID, or canonical "provider/modelId" reference.
--- Table: substring match with optional latest resolution.
---@alias pi.ModelEntry string|pi.ModelSpec

---@class pi.ModelSpec
---@field match string Substring to match against model IDs (case-insensitive), or exact ID when `exact` is true
---@field exact? boolean If true, `match` is treated as an exact model ID or "provider/modelId" (case-sensitive) instead of a substring
---@field latest? boolean If true, pick the model whose ID sorts last among matches

--- Model and thinking preferences applied when a session starts. `models` also
--- accepts the pre-named-domain shorthands `{ "a", "b" }` (array) and `"a"`
--- (string), both normalised by `setup()` into `{ cycle = <that value> }`.
---@class pi.ModelsConfig
---@field cycle? pi.ModelEntry[] Models cycled by :PiCycleModel and listed by the model picker (default: nil = the engine's own list)
---@field default? string Model applied to new sessions, as "provider/modelId" or a bare model id (default: nil = whatever the engine defaults to)
---@field thinking? string Thinking level applied to new sessions: "off"|"minimal"|"low"|"medium"|"high"|"xhigh"|"max" (default: nil = engine default)

---@class pi.DialogConfig
---@field border string|string[]
---@field max_width number max width as fraction of screen (<1) or columns (>=1)
---@field max_height number max height as fraction of screen (<1) or lines (>=1)
---@field keys pi.DialogKeys

---@class pi.AskKeys
---@field down pi.KeySpecs Move the cursor down one option
---@field up pi.KeySpecs Move the cursor up one option
---@field next_question pi.KeySpecs Go to the next question
---@field prev_question pi.KeySpecs Go to the previous question
---@field first pi.KeySpecs Jump to the first option (like vim's `gg`)
---@field last pi.KeySpecs Jump to the last option (like vim's `G`)
---@field select pi.KeySpecs Confirm the cursored option (single-select: tick it and move on; multi-select: toggle it)
---@field toggle pi.KeySpecs Toggle the cursored option in a multi-select question
---@field clear pi.KeySpecs Clear every selection of the current question
---@field free_text pi.KeySpecs Answer the current question with free text instead of an option
---@field submit pi.KeySpecs Send the answers to the model (only when every question is answered)
---@field hide? pi.KeySpecs Close the float without answering: the request stays queued (the model keeps waiting) and `:PiAttention` reopens it with every answer already given (default "q")
---@field cancel pi.KeySpecs Cancel the ask; the model then gets "no answers" and must state its assumption (default `<Esc>` / `ZQ`). A cancel spec that lists `hide`'s key wins over it, so an older configuration that kept `q` in `cancel` keeps cancelling instead of hiding

---@class pi.AskConfig
---@field enabled? boolean Inject the bundled ask extension (the `ask` tool) into parent RPC processes (default true). Sub-sessions never get it
---@field max_questions? integer Maximum number of questions per ask call; more is rejected with a correctable error (default 4)
---@field max_options? integer Maximum number of options per question; more is rejected with a correctable error (default 4)
---@field allow_free_text? boolean Offer a free-text answer in addition to the options, and accept text-only questions (default true)
---@field timeout_ms? integer|nil Milliseconds to wait for an answer before the ask is cancelled; nil waits forever (default nil)
---@field ui? "float" Presentation of the ask dialog (default "float", the only supported value)
---@field keys pi.AskKeys Keymaps inside the ask dialog

--- A single styled text chunk: { text, hl_group? }.
---@alias pi.CustomBlockChunk string[]

--- A line of styled chunks.
---@alias pi.CustomBlockLine pi.CustomBlockChunk[]

--- Return value from on_widget to render a custom block inline in history.
---@class pi.CustomBlock
---@field target "history" Where to render the block.
---@field block "custom" Block type.
---@field content pi.CustomBlockLine[] Lines of styled chunks to render.

--- A custom dynamic @-mention provider (see `mention_providers`).
--- The function returns the context text to attach; nil or empty attaches nothing.
---@alias pi.MentionProviderFn fun(): string?

---@class pi.CliConfig
---@field bin string Path to the `pi` executable.
---@field args string[] Extra startup args for every RPC process. pi.nvim filters args that conflict with RPC mode.

---@class pi.RpcAdapterContext
---@field set_commands fun(commands: pi.SlashCommand[]) Replace the shared slash-command cache.

---@class pi.RpcConfig
---@field map_command? fun(cmd: table, ctx: pi.RpcAdapterContext): table? Map or drop outbound RPC commands.
---@field map_event? fun(msg: table, ctx: pi.RpcAdapterContext): table? Map or drop inbound RPC events.

---@class pi.SubagentViewerConfig
---@field width? number Width in columns (>=1) or fraction of editor width (<1, default 0.7)
---@field height? number Height in lines (>=1) or fraction of editor height (<1, default 0.75)
---@field border? string|string[] Float border style (default "rounded")
---@field statusline? boolean Show statusline in viewer footer (default true)
---@field worktree? boolean Show the viewed session's worktree in that footer as a `󰙅 <name>` badge — the checkout the conversation ran in, which the title (display name + status) and the token/model chunks cannot say. Only a *linked* worktree is badged, and only the footer carries it, so `statusline = false` hides it too (default true).
---@field todo? pi.SubagentViewerTodoConfig Todo footer chunk and `T` list panel inside the viewer

---@class pi.SubagentViewerTodoConfig
---@field enabled boolean show the todo footer chunk and the `T` panel
---@field auto_open boolean auto-open the panel when todos first appear
---@field position "below"|"above" panel position inside the viewer
---@field height number panel height as a fraction of the viewer height
---@field max_items integer max todo items shown in the panel

---@class pi.SubagentConfig
---@field enabled? boolean Inject subagent.ts extension (default true)
---@field max_children? integer Max live child processes per lineage (default 5; auto-closes oldest settled child to make room)
---@field report_mode? "last_message" Report mode when sub-session completes (default "last_message")
---@field default_config? "inherit"|"default" Sub-session model/thinking default (default "inherit")
---@field max_batch_size? integer Max items per dispatch_subagents batch (default 5)
---@field max_messages_per_run? integer Max `message_subagent` messages per child run (default 5; 0 disables the cap)
---@field message_default_mode? "steer"|"queue" Default delivery mode when `message_subagent` states none (default "steer")
---@field batch_timeout_ms? integer Default wait_subagents timeout (default 300000)
---@field batch_ttl_hours? integer Hours to retain completed batch records (default 24)
---@field tools? string[] Child tool allowlist (default: nil — inherit every tool)
---@field show_full_ids? boolean Show full UUIDs in sub-agent tool rows (default false; truncated)
---@field reap_after_minutes? number Minutes a settled child process idles before auto-close (default 30; 0 disables event-driven reaping)
---@field reap_sweep_minutes? number Minutes between periodic idle sweeps (default 10; 0 disables the sweep)
---@field worktree? pi.SubagentWorktreeConfig Child checkouts created by dispatch items
---@field sessions_list? pi.SubagentSessionsListConfig
---@field viewer? pi.SubagentViewerConfig Float window sizing for the sub-session viewer

---@class pi.SubagentWorktreeConfig
---@field setup? boolean Run `worktree.setup_cmd` in a freshly created child checkout (default false: a dispatch already pays a `git worktree add` plus the `.worktreeinclude` copy, and dependency installs would run once per child). A dispatch item's `create.setup` overrides it.

---@class pi.SubagentSessionsListConfig
---@field show_dormant? boolean Show closed (dormant) children in :PiSessions (default false; use :PiSubSwitch)
---@field show_completed? "all"|"unread"|"none" Completed children in :PiSessions (default "unread")
---@field show_failed? "all"|"unread"|"none" Failed children in :PiSessions (default "unread")
---@field collapse_children? boolean Collapse sub-sessions by default (alias for sessions_list.collapse_subsessions)
---@field collapsed? boolean Alias for collapse_children

--- Prewarming of the pi backend process: the `pi --mode rpc` child every
--- session talks to. Booting it costs 1.3-2.8 s on a warm machine (bun startup,
--- pi core, the bundled extensions) while the chat UI is interactive in
--- ~110-150 ms, so the first `<leader>ap` used to spend that boot on the
--- keypress. Spawning the backend starts no turn and writes no session file, so
--- prewarming cannot pollute the session history; a warm process is adopted by
--- the session that opens in the same tab/cwd and stopped otherwise.
---@class pi.StartupOptions
---@field prewarm "vim_enter"|"on_first_open"|"off" When to spawn the warm backend: "vim_enter" (default) spawns one for the current tab right after startup (after `prewarm_delay_ms`), so the first session creation in that tab adopts it instead of paying the boot; "on_first_open" spawns nothing at startup — the process starts when a session opens, as it always did; "off" disables prewarming (and stops a process an earlier setup() warmed). An unknown value falls back to the default.
---@field prewarm_delay_ms integer Milliseconds to wait after VimEnter before spawning (default 0: the spawn is already deferred one event-loop tick, which keeps it off the startup path). Increase it to let the editor settle first; negative values are treated as 0.

---@class pi.Options
---@field cli pi.CliConfig
---@field rpc pi.RpcConfig
---@field startup pi.StartupOptions Backend prewarming (see doc/configuration.md)
---@field agent_dir? string Override the π agent directory (default: $PI_CODING_AGENT_DIR or ~/.pi/agent)
---@field debug boolean Enable RPC debug logging to stdpath("log")/pi/<session>/rpc.log
---@field models pi.ModelsConfig|pi.ModelEntry[]|string Preferred models for cycling and :PiSelectModel. The array and bare-string shorthands (`{ "a", "b" }` / `"a"`) are normalised to `{ cycle = <value> }` by `setup()`
---@field keymaps pi.KeymapsConfig Global entry points registered by setup() (default: registered under `<leader>a`)
---@field spinner pi.SpinnerPreset|string[]|{ refresh_rate?: integer, frames: string[] } preset name or custom
---@field show_thinking boolean
---@field assistant_render? "grouped"|"classic" How assistant messages render in the history: "grouped" (default) folds each run of consecutive thinking/tool calls into one expandable summary row and labels the assistant once per turn; "classic" keeps the flat per-message block waterfall (default: "grouped")
---@field assistant_files_max? integer Maximum number of per-file rows a collapsed grouped run shows: more files are counted in a trailing `⋯ +N more files` row. `0` shows every file; failing calls are never capped (default: 10)
---@field turn_separator? boolean Extra blank line between conversation turns (default: true)
---@field turn_stats? boolean Append the run's generation speed (output tokens per second) to the turn's completion marker in the history (default: true)
---@field user_message_align "left"|"right" Horizontal alignment of user message blocks in the history: "left" keeps the label and body flush left, "right" (default) pushes both to the window's right edge (default: "right")
---@field user_message_max_width number Widest a right-aligned user message box may get: a fraction of the history text width (<= 1, so `1` is the whole column) or a column count (> 1); 0 = no cap. A fraction is the useful form: prose reads best at 45-75 characters per line, and 0.75 lands at ~58 columns in an 80-column chat column (default: 0.75). Only read when `user_message_align = "right"`
---@field user_message_min_width number Narrowest a right-aligned user message box may get, in columns — a very short message still renders as a box of this width, and it lifts a cap that falls below it; 0 = let the content decide (default: 24). Only read when `user_message_align = "right"`
---@field expand_startup_details boolean Default expand/collapse state for the startup block (skills, extensions, startup announcements). Always rendered; Tab on the block or API call toggles (default: false — the startup block starts collapsed and one Tab opens it).
---@field timestamp_format string Format string passed to os.date for chat message timestamps. Shipped default is `"%b %-d, %H:%M"` (`"%b %#d, %H:%M"` on Windows — same non-padded day, platform-specific os.date flag): locale month, day and time, with no year. The year is dropped on purpose: a chat turn is seconds old, so the year is noise, and the session file already carries full timestamps.
---@field panels pi.Panels
---@field labels pi.Labels
---@field layout pi.LayoutConfig
---@field statusline pi.StatusLineConfig
---@field diff pi.DiffConfig
---@field attention pi.UiAttentionConfig
---@field terminal_status pi.TerminalStatusConfig
---@field reload pi.ReloadConfig
---@field quickfix pi.QuickfixConfig
---@field abort pi.AbortConfig
---@field tree pi.TreeConfig
---@field worktree pi.WorktreeConfig
---@field subagent pi.SubagentConfig
---@field vision pi.VisionConfig
---@field title pi.TitleConfig
---@field todo pi.TodoConfig
---@field search_tools pi.SearchToolsConfig
---@field sessions_list pi.SessionsListConfig
---@field tasks_panel pi.TasksPanelConfig
---@field loop pi.LoopConfig Session-scoped timed loops (`/loop`, `:PiLoop`)
---@field goal pi.GoalConfig Session-scoped persistent goal (`/goal`, `:PiGoal`): a stated objective with an independent evaluator, auto-continuing until verified done; turns default to 100 with no hard upper bound, `turns = 0` means no budget, and a recovered goal resumes paused
---@field background_tasks pi.BackgroundTasksConfig Completion-wake policy for the bundled background-bash extension (see doc/extensions.md#the-completion-wake-gate)
---@field compaction? pi.CompactionConfig Compaction observability (the :PiCompactions timeline, the statusline countdown) and the bundled pi2-compaction extension
---@field diff_review pi.DiffReviewConfig
---@field zen pi.ZenConfig
---@field copy pi.CopyConfig Copy-source-text keymap (`yy` is deliberately left native)
---@field prompt pi.PromptConfig
---@field completion pi.CompletionConfig @-mention completion: glyphs, compact labels, directories first
---@field render pi.RenderConfig
---@field dialog pi.DialogConfig
---@field ask pi.AskConfig The bundled ask tool: a bounded set of multiple-choice questions the model blocks on (see doc/ask.md)
---@field verbs pi.VerbsConfig Verb pairs for status messages, picked randomly per run
---@field mention_providers? table<string, pi.MentionProviderFn|pi.MentionProviderSpec> Custom dynamic @-mention providers: name → function returning context text (or a spec table with fn/description/lang). Mentioning `@name` attaches the returned text to the message.
---@field on_widget? fun(key: string, lines: string[]?, placement: string?): pi.CustomBlock? Handle extension setWidget calls. Return a custom block to render inline in history, or nil to ignore. Not called for `:startup` widgets (keys ending with `:startup`), which are always stored as startup announcements and rendered in the system preamble.

---@class pi.ConfigModule
---@field options pi.Options
local M = {}

local Os = require("pi.os")

math.randomseed(os.time())

---@type pi.Options
local defaults = {
    cli = {
        bin = "pi",
        args = {},
    },
    rpc = {
        map_command = nil,
        map_event = nil,
    },
    agent_dir = nil,
    debug = false,
    -- Warm backend process: spawn it right after startup so the first session
    -- adopts it instead of paying ~1.3-2.8 s of boot on the keypress.
    startup = {
        prewarm = "vim_enter",
        prewarm_delay_ms = 0,
    },
    -- Model / thinking preferences. `cycle` may also be written as the
    -- top-level shorthand `models = { "a", "b" }` or `models = "a"`; setup()
    -- normalises both to `{ cycle = <value> }`.
    models = {
        cycle = nil,
        default = nil,
        thinking = nil,
    },
    -- Global entry points registered at setup() time (false = disabled).
    keymaps = {
        global = true,
        toggle = "<leader>ap",
        new_tab = "<leader>aP",
        model = "<leader>am",
        model_all = "<leader>aM",
        sessions = "<leader>as",
        resume = "<leader>ar",
        tree = "<leader>at",
        -- Opt-in: the background-task panel is a power tool, not a way in to π².
        tasks = false,
    },
    spinner = "robot",
    show_thinking = true,
    -- "grouped" folds runs of thinking/tool calls into one summary row;
    -- "classic" renders every block in the flat waterfall.
    assistant_render = "grouped",
    -- Per-file rows a collapsed grouped run pins before the `+N more files` row;
    -- 0 lists every file (failures are always listed).
    assistant_files_max = 10,
    turn_separator = true,
    -- Append the generation speed (`58 tok/s`) to the turn's completion marker.
    turn_stats = true,
    -- "left" or "right" (default) alignment of user message blocks.
    user_message_align = "right",
    -- Width bounds of a right-aligned box: `user_message_max_width` is a
    -- fraction of the history width (<= 1) or a column count (> 1), 0 = no cap;
    -- `user_message_min_width` is a column floor, 0 = the content decides.
    user_message_max_width = 0.75,
    user_message_min_width = 24,
    expand_startup_details = false,
    -- Locale month, non-padded day and time — the year is omitted: the chat
    -- turn is recent enough that the year is noise (`%#d` on Windows).
    timestamp_format = Os.is_windows() and "%b %#d, %H:%M" or "%b %-d, %H:%M",
    panels = {
        history = { title = "π" },
        prompt = { title = "prompt", bash_title = "bash" },
        attachments = { title = "attached" },
    },
    labels = {
        user_message = "",
        agent_response = "󰚩",
        system_error = "󱚟",
        tool = "󰻂",
        tool_success = "",
        tool_failure = "",
        steer_message = "󰾘",
        follow_up_message = "󱇼",
        vision_pending = "󰈈",
        thinking = "󰟶",
        compaction = "󰏗",
        loop_message = "↻",
        goal_message = "◎",
        attachment = "",
        attachments = "",
        error = "",
    },
    layout = {
        default = "side",
        side = {
            position = "left",
            width = 0.55,
            full_tab = "always",
            panels = {
                history = { winbar = true },
                prompt = { winbar = true },
                attachments = { winbar = true },
            },
        },
        float = {
            width = 120,
            height = 0.85,
            border = "rounded",
        },
    },
    statusline = {
        layout = {
            left = { "context", "  ", "attention", "  ", "queue", "  ", "goal", "  ", "loop", "  ", "compaction" },
            center = { "spinner" },
            right = { "model", " · ", "thinking" },
        },
        components = {
            tokens = { icon = "" },
            cache = { icon = "󰆼" },
            cost = { icon = "" },
            compaction = { icon = false, countdown = "near", near = 80 },
            context = { icon = "", warn = 70, error = 90 },
            attention = { icon = "󰵚", hidden_icon = "󰆆", counter = false },
            model = { icon = false, provider = "ambiguous", provider_aliases = { cliproxyapi = "cpa" } },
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
    diff = {
        icons = {
            note = "󰆈",
        },
        context = {
            base = nil,
            step = 5,
        },
        keymap_hints = "dialog",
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
    attention = {
        auto_open_on_prompt_focus = true,
        notify_on_completion = true,
    },
    terminal_status = {
        enabled = true,
        app = "pi",
        tmux = true,
        wezterm = true,
    },
    reload = {
        mode = "silent",
    },
    quickfix = {
        grep = true,
        find = false,
        glob = false,
    },
    abort = {
        enabled = true,
        timeout = 1500,
        message = "Press <Esc> again to abort",
    },
    tree = {
        enabled = true,
    },
    search_tools = {
        enabled = true,
    },
    worktree = {
        setup_cmd = nil,
        repo_setup = false,
        base_ref = "head",
        snapshot_before_remove = true,
        lock = true,
        retention = {
            enabled = true,
            max_count = 25,
            max_age_days = 14,
            snapshot_days = 30,
            sweep_locks = true,
        },
    },
    subagent = {
        enabled = true,
        max_children = 5,
        -- `tools` is intentionally absent: the default is nil = inherit every
        -- tool, and vim.tbl_deep_extend cannot express a nil default. Set it to
        -- a list of tool names to constrain every child spawned from now on.
        report_mode = "last_message",
        default_config = "inherit",
        max_batch_size = 5,
        max_messages_per_run = 5,
        message_default_mode = "steer",
        batch_timeout_ms = 300000,
        batch_ttl_hours = 24,
        show_full_ids = false,
        reap_after_minutes = 30,
        reap_sweep_minutes = 10,
        worktree = {
            setup = false,
        },
        sessions_list = {
            collapse_children = false,
            show_dormant = false,
            show_completed = "unread",
            show_failed = "unread",
        },
        viewer = {
            width = 0.7,
            height = 0.75,
            border = "rounded",
            statusline = true,
            worktree = true,
            todo = {
                enabled = true,
                auto_open = false,
                position = "below",
                height = 0.35,
                max_items = 20,
            },
        },
    },
    vision = {},
    title = {
        enabled = true,
        max_chars = 40,
        max_width = 32,
        lang = nil,
        model = nil,
        refine = true,
        refine_after_turns = 2,
        avoid_siblings = 12,
    },
    todo = {
        enabled = true,
        remind_after_turns = 3,
        max_items = 20,
        panel = {
            auto_open = true,
            open_with_chat = true,
            height = 0.5,
            position = "right",
            width = 0.2,
            order = 2,
            hide_when_empty = true,
        },
    },
    sessions_list = {
        mode = "follow",
        auto_open = true,
        collapse_subsessions = false,
        position = "left",
        width = 0.2,
        height = 12,
        order = 1,
        float = {
            width = 0.5,
            height = 0.4,
            border = "rounded",
        },
        confirm_close_child = true,
        confirm_close_session = true,
        confirm_close_group = true,
    },
    tasks_panel = {
        mode = "follow",
        position = "right",
        width = 0.2,
        height = 12,
        order = 3,
        auto_open = true,
        open_with_chat = true,
    },
    loop = {
        default_interval_ms = 600000,
        max_consecutive_failures = 3,
        context = "reuse",
        keep_rounds = 5,
        persist = true,
        persist_dir = nil,
        cron = {
            default_tz = nil,
            jitter_ms = 0,
        },
        self_paced = {
            min_interval_ms = 60000,
            max_interval_ms = 3600000,
        },
        panel = {
            position = "right",
            width = 0.2,
            height = 0.35,
            order = 1,
            auto_open = true,
            open_with_chat = false,
        },
        console = {
            width = 0.85,
            height = 0.8,
            border = "rounded",
        },
    },
    goal = {
        enabled = true,
        default_turns = 100,
        max_tokens = 0,
        max_cost = 0,
        max_wall_ms = 0,
        no_progress_limit = 3,
        evaluator = {
            model = nil,
            thinking_level = "low",
        },
        evaluator_max_chars = 20000,
        evaluator_timeout_ms = 120000,
        verify_timeout_ms = 120000,
        verify_max_output_bytes = 8192,
        stop_policy = {
            command = "",
            timeout_ms = 30000,
        },
        resume_policy = "recovered",
        panel = {
            position = "right",
            width = 0.2,
            height = 0.4,
            order = 2,
            auto_open = true,
            open_with_chat = false,
        },
    },
    background_tasks = {
        wake_on_completion = "never",
        wake_budget = 2,
        wake_cache_window_ms = 300000,
    },
    compaction = {
        panel = {
            mode = "float",
            width = 100,
            height = 22,
            order = 4,
        },
        extension = {
            enabled = true,
            cleaner = {
                enabled = true,
                max_read = 50,
                max_modified = 100,
                drop_temp = true,
                drop_build = true,
                strip_previous_lists = true,
            },
            checkpoint = {
                enabled = false,
                model = nil,
                thinking_level = nil,
                language = "auto",
                max_words = 1500,
            },
            state = {
                enabled = true,
                max_tokens = 1000,
            },
            prune = {
                enabled = false,
                high_water = 0.7,
                min_turns = 8,
            },
            owner = {
                detect = true,
            },
        },
    },
    diff_review = {
        width = 0.8,
        height = 0.8,
        border = "rounded",
        list = {
            position = "left",
            width = 30,
        },
    },
    dialog = {
        border = "rounded",
        max_width = 0.8,
        max_height = 0.8,
        keys = {
            confirm = nil,
            cancel = nil,
        },
    },
    ask = {
        enabled = true,
        max_questions = 4,
        max_options = 4,
        allow_free_text = true,
        timeout_ms = nil,
        ui = "float",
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
            -- `q` closes the float without answering (the same "close the window"
            -- `q` the diff review binds, and the key Vim's own special buffers
            -- use); `ZZ`/`<Esc>`/`ZQ` are the keys that decide. A cancel spec
            -- that still lists `q` wins, for configurations written before
            -- `hide` existed.
            hide = "q",
            cancel = { "<Esc>", "ZQ" },
        },
    },
    zen = {
        width = nil,
        keys = {
            toggle = nil,
            exit = nil,
        },
    },
    copy = {
        key = "gy",
    },
    prompt = {
        history = {
            enabled = true,
            max = 500,
        },
        draft = {
            enabled = true,
        },
        keys = {
            cycle_thinking = "<Tab>",
        },
        paste_image = true,
        image_compress = {
            enable = true,
            max_dimension = 1568,
            quality = 80,
            format = "keep",
            tool = "auto",
            scope = "all",
        },
    },
    -- @-mention completion (`@` in the prompt): glyphs, compact labels and the
    -- directory-first ordering of a trailing-slash query.
    completion = {
        icons = true,
        compact_paths = true,
        dir_first = true,
        prompt_labels = true,
    },
    render = {
        engine = "render-markdown",
    },
    verbs = {
        use_defaults = true,
        pairs = {
            { "rm -rf'ing /", "rm -rf'd /" },
            { "Cooking spaghetti", "Cooked" },
            { "Burning tokens", "Burned tokens" },
            { "Shaving yaks", "Shaved yak" },
            { "Racking up debt", "Racked up debt" },
            { "Mining bitcoins", "Mined ₿" },
            { "Stacking overflow", "Stacked overflow" },
            { "Deploying on Friday", "Deployed on Friday" },
            { "Jiggling wiggling", "Jiggled wiggled" },
            { "Rewriting in Rust", "Rewrote in Rust" },
            { "Git blaming", "Git blamed" },
            { "Tail-recursing", "Stack overflowed" },
            { "Making no mistakes", "Made no mistakes" },
            { "Dangerously skipping permissions", "Dangerously skipped permissions" },
            { "Agently replacing you", "Agently replaced you" },
        },
    },
    on_widget = nil,
    mention_providers = {},
}

---@type pi.Options
M.options = vim.deepcopy(defaults)

--- Normalise the accepted `models` shorthands into the named-domain shape.
--- Older configs wrote the cycle list as `models = { "a", "b" }` (array) or
--- plain `models = "a"`; both mean `models = { cycle = <that value> }`. The
--- conversion lives here, once, so every reader only ever sees
--- `pi.ModelsConfig` and no call site has to know two shapes.
---@param models pi.ModelsConfig|pi.ModelEntry[]|string|nil
---@return pi.ModelsConfig|nil
local function normalize_models(models)
    if type(models) == "string" then
        return { cycle = { models } }
    end
    if type(models) ~= "table" then
        return models
    end
    if vim.islist(models) then
        return { cycle = models }
    end
    -- `models = { cycle = "a" }` (a single entry written without the array)
    -- is lifted to a one-element list so `#cycle` and the resolvers agree.
    if type(models.cycle) == "string" or type(models.cycle) == "table" and not vim.islist(models.cycle) then
        models.cycle = { models.cycle }
    end
    return models
end

---@param opts? pi.Options
function M.setup(opts)
    ---@diagnostic disable-next-line: undefined-field -- `bin` was removed; read only to raise a helpful error
    if opts and opts.bin ~= nil then
        error("pi.nvim: `bin` was removed; use `cli = { bin = ... }`", 2)
    end

    -- Stash user verbs before deep-extend mangles the list.
    local user_verbs = opts and opts.verbs or nil
    if opts then
        opts = vim.deepcopy(opts)
        opts.verbs = nil
        opts.models = normalize_models(opts.models)
    end

    -- Deepcopy `defaults` into the merge: tbl_deep_extend keeps a *reference*
    -- to the first source's nested tables, so `options.subagent` used to BE
    -- `defaults.subagent`. Any in-place write to a nested option (the natural
    -- thing a test or a user plugin does) then landed in the module-local
    -- defaults and survived every later setup() (G31). Copying here makes
    -- "setup() restores the defaults" true again, at the cost of one deepcopy
    -- of a small table per setup() call (setup is a once-per-session call).
    M.options = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})

    -- Resolve verbs: merge or replace based on use_defaults.
    if user_verbs then
        local use_defaults = user_verbs.use_defaults
        if use_defaults == nil then
            use_defaults = defaults.verbs.use_defaults
        end
        local user_pairs = user_verbs.pairs or {}
        if use_defaults then
            local merged = vim.deepcopy(defaults.verbs.pairs) --[[@as pi.VerbPair[] ]]
            vim.list_extend(merged, user_pairs)
            M.options.verbs = { use_defaults = true, pairs = merged }
        else
            M.options.verbs = { use_defaults = false, pairs = user_pairs }
        end
    end

    -- The bundled vision extension re-reads its model reference from a
    -- runtime file on every input event, so live setup() calls apply to
    -- already-spawned RPC processes.
    require("pi.vision").publish(M.options.vision and M.options.vision.model)

    -- The bundled auto-title extension re-reads its options from a runtime
    -- file on every turn_end event; same live-reload rationale as vision.
    require("pi.title").publish(M.options.title)

    -- The bundled todo extension re-reads its options from a runtime file on
    -- every context event; same live-reload rationale as title/vision.
    require("pi.todo.tool_ui").publish(M.options.todo)

    -- The bundled bg-tasks extension re-reads its completion-wake policy from a
    -- runtime file at every paid-turn decision; same live-reload rationale. The
    -- file also carries `present`, which the module refreshes on focus changes.
    require("pi.tasks").publish(M.options.background_tasks)

    -- The bundled pi2-compaction extension re-reads its whole option tree
    -- (cleaner / checkpoint / state / prune / owner) from a runtime file on
    -- every compaction event, so live setup() calls apply without respawning
    -- the RPC process (same rationale as vision/title/todo/bg-tasks).
    require("pi.compaction.extension").publish(M.options.compaction and M.options.compaction.extension)

    -- The bundled ask extension re-reads its options (enabled / limits /
    -- allow_free_text / timeout_ms) from a runtime file on every tool call and
    -- before_agent_start event, so live setup() calls apply without respawning
    -- the RPC process (same rationale as todo/title/bg-tasks).
    require("pi.ask").publish(M.options.ask)

    -- The bundled goal extension re-reads its options from a runtime file on
    -- every relevant event; same live-reload rationale as todo/ask.
    require("pi.goal").publish(M.options.goal)
end

--- Resolve a config value that may be a function, merging the result with
--- a fallback table when provided.
---@generic T
---@param value T|fun(): T
---@param fallback? T
---@return T
local function resolve(value, fallback)
    if type(value) ~= "function" then
        return value
    end
    local result = value()
    if fallback and type(result) == "table" and type(fallback) == "table" then
        return vim.tbl_deep_extend("force", fallback, result)
    end
    return result
end

--- Resolve layout.default (may be a string or a function returning one).
---@return pi.LayoutMode
function M.resolve_default_layout_mode()
    return resolve(M.options.layout.default) --[[@as pi.LayoutMode]]
end

--- Resolve layout.side (may be a table or a function returning a partial table).
---@return pi.SideLayout
function M.resolve_side_layout()
    return resolve(M.options.layout.side, defaults.layout.side) --[[@as pi.SideLayout]]
end

--- Resolve layout.float (may be a table or a function returning a partial table).
---@return pi.FloatLayout
function M.resolve_float_layout()
    return resolve(M.options.layout.float, defaults.layout.float) --[[@as pi.FloatLayout]]
end

--- Pick a random verb pair, returns { active, done }.
--- Falls back to { "Working", "Completed" } if no custom verbs.
---@return pi.VerbPair
function M.random_verbs()
    local pairs = M.options.verbs and M.options.verbs.pairs
    if not pairs or #pairs == 0 then
        return { "Working", "Completed" }
    end
    local pick = pairs[math.random(#pairs)]
    if pick[1] == "Deploying on Friday" and os.date("*t").wday ~= 6 then
        return M.random_verbs()
    end
    return pick
end

return M
