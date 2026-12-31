# Highlight groups

All highlight groups are defined with `default = true`, so they can be overridden by your colorscheme or by a later `vim.api.nvim_set_hl` call. Most groups are computed from your base colorscheme at load time (pulling from `Normal`, `Title`, `Function`, `Special`, `Comment`, `WarningMsg`, `DiagnosticError`, `DiagnosticWarn`, `DiagnosticOk`, `CursorLine`, and the diff/gitsigns groups), rather than linking directly to another group. Definitions are (re)applied on `ColorScheme` and `VimEnter`, so switching themes keeps π colors in sync. Run `:hi PiGroupName` at any time to see the current value.

## Chat history

| Group | Role |
| --- | --- |
| `PiUserMessageLabel` | Inline label in front of a user message |
| `PiLoopMessageLabel` | Tag in front of a user message submitted by a timed loop (`  ↻ loop <id> · #<iteration>`; glyph from `labels.loop_message`) |
| `PiGoalMessageLabel` | UI-only tag for a goal-driven turn (`◎ Goal · turn <n>/<max>`, or `◎ Goal · turn <n>` without a budget; glyph from `labels.goal_message`) and the `#<turn> <verdict>` prefix in the Goal panel's history (from `DiagnosticInfo`) |
| `PiUserBody` | Body text of user messages |
| `PiAgentResponseLabel` | Inline label in front of an agent response |
| `PiDebugLabel` | Inline label for debug entries |
| `PiStartupLabel` | Inline label for the startup block |
| `PiStartupHint` | The `Loading resources…` row shown before startup data arrives |
| `PiStartupDetail` | Detail lines inside the startup block |
| `PiStartupError` | Error lines inside the startup block |
| `PiSystemErrorIcon` | Icon for system-error entries in the history |
| `PiSystemNote` | One dim line per background-task delivery report in the history (links to `Comment`) |
| `PiErrorRail` | Vertical rail drawn alongside hard-wrapped error lines |
| `PiCompactionLabel` | Icon label for compaction summaries |
| `PiCompactionText` | Body text inside compaction summaries |
| `PiCompactionHint` | Neutral compaction notices in the chat (a cancellation, a finished compaction); no longer used for a collapsed-summary hint row |
| `PiCompactionMeta` | Metadata rows inside an expanded compaction summary (file counts, summary usage) |
| `PiCompactionWarn` | Failure rows inside an expanded compaction summary (aborted, retry pending, error) |
| `PiMessageDateTime` | Timestamp next to messages |
| `PiSteerDelivered` | Delivered steer tag (`labels.steer_message`) next to a message that entered the conversation as a steer |
| `PiFollowUpDelivered` | Delivered follow-up tag (`labels.follow_up_message`) next to a message that entered the conversation as a follow-up |
| `PiMessageAttachments` | Attachment summary under a message |
| `PiPendingQueueLabel` | Label/icon for pending queued messages (history preview rows and statusline `queue` count) |
| `PiPendingQueueText` | Text of pending queued messages |
| `PiThinking` | Thinking block header label (and expanded body) |
| `PiThinkingPreview` | Thinking content preview on the collapsed single-line header (subdued, italic) |
| `PiMention` | Highlighted `@mention` in the prompt and history |
| `PiCommand` | Highlighted `/command` on the first line of the prompt |
| `PiWelcome` | Legacy: formerly the welcome text on an empty chat; retained for compatibility, no longer painted by the startup block |
| `PiWelcomeHint` | Legacy: formerly the hint text under the welcome; retained for compatibility, no longer painted by the startup block |
| `PiBusy` | "Agent is working" status text |
| `PiBusyTime` | Elapsed time counter next to the busy status |
| `PiAbortHint` | "Press <Esc> again to abort" hint in the statusline center |
| `PiAborted` | Transient "Aborted" confirmation in the statusline center + in-history abort marker |
| `PiWarning` | Inline warning lines |
| `PiError` | Inline error lines |
| `PiDebug` | Inline debug lines |

## @-mention completion

| Group | Role |
| --- | --- |
| `PiPathIcon` | Glyph in front of a `@`-mention completion label — in the completion popup and in the prompt label |
| `PiPathIconDir` | Glyph in front of a directory label; it takes `PiCommand`'s bold accent so a folder still reads as a folder |

The parent prefix a compact label dropped (`lua/`) is shown in the completion client's own detail column — blink.cmp's
right-aligned `labelDetails.description`, Vim's `menu` column — and keeps that client's highlight rather than a π² group.

## Direct bash blocks

| Group | Role |
| --- | --- |
| `PiBashHeader` | Header row of a direct bash (`!`) block |
| `PiBashOutput` | Output body of a direct bash block |

## Tool blocks

| Group | Role |
| --- | --- |
| `PiToolBorder` | Tool block indent / fold glyphs |
| `PiToolBody` | Shared background painting a tool / bash block as one continuous container (header → footer) |
| `PiToolRunning` | Spinner on a running tool's header row and on a live grouped run's summary row |
| `PiToolHeader` | Tool block header row (tool name) |
| `PiToolCall` | Tool input / call summary (main body level, normal text color) |
| `PiToolOutput` | Tool output body (receded, italic) |
| `PiToolStatus` | Tool status line (completed / rejected / aborted) |
| `PiToolInlineDone` | Status text of a finished inline tool (e.g. `read`) |
| `PiToolCollapsed` | `+N lines` / `…N lines` markers on collapsed blocks |
| `PiToolError` | Tool error output |
| `PiTableBorder` | Table border inside tool output |
| `PiTableHeader` | Table header row inside tool output |
| `PiDiffAdd` | Added lines inside inline tool diffs (links to `DiffAdd`) |
| `PiDiffDelete` | Removed lines inside inline tool diffs (links to `DiffDelete`) |
| `PiDiffLineNr` | Line numbers inside inline tool diffs |
| `PiDiffAddSign` | The `+` sign on added diff lines (semantic color from `DiffAdd`) |
| `PiDiffDeleteSign` | The `-` sign on removed diff lines (semantic color from `DiffDelete`) |

A grouped [run](ui.md#assistant-runs) adds no groups of its own: its summary row reuses `PiToolBorder` for the fold glyph, `PiToolHeader` for the text and `PiToolRunning` for the live spinner after the fold. Its pinned rows are segmented rather than painted with one whole-row group: a failure row uses `PiToolError` for the failure glyph, `PiToolHeader` for the icon and tool name, `PiToolStatus` for the gaps and ` — ` separator, and `PiToolCall` for the input detail and reason; a ledger file row uses `PiToolHeader` for its icon/verbs and `PiToolCall` for the path/diffstat; the directory header and the `⋯ +N more files` cap row use `PiToolStatus`. An expanded grouped member's failure footer uses `PiToolError` for the failure glyph, `PiToolCall` for the reason and `PiToolBody` as the line background; classic mode and standalone breaker tools keep the classic `PiToolError` status footer. No new groups are defined.

## Terminal colours in tool output (`PiAnsi*`)

Tool output carrying ANSI SGR sequences is highlighted with **dynamically generated** groups, one per distinct style, named `PiAnsi` plus a canonical encoding of the style — e.g. `PiAnsii1________________` (ANSI palette 1, no attributes) or `PiAnsir255_105_180_______` (24-bit colour). They are the one family in this document that is **not** defined at load time: a group is created the first time a tool result uses that style, and every group is re-resolved on `ColorScheme` so switching themes repaints the colours.

They cannot be listed one by one, but they are predictable and overridable:

- Colours are resolved through your colorscheme's semantic groups where one matches, so a theme change flows through automatically. ANSI 1/9 borrow `DiagnosticError`, 2/10 `DiagnosticOk`, 3/11 `DiagnosticWarn`, 4/12 `DiagnosticInfo`, 5/13 `Constant`, 6/14 `DiagnosticHint`, 0/7/8/15 `Normal`/`Comment`. Any 16-colour entry without a usable theme colour falls back to the standard xterm palette; 256-colour and 24-bit values are converted to RGB (`ctermfg`/`ctermbg` is set for palette indices, so terminals without truecolor still get the right index).
- A span extmark carries `priority = 300`, above `PiToolOutput`/`PiBashOutput` (200) and treesitter, so the colour wins inside a block.
- To restyle a specific one, define it yourself — an explicit `vim.api.nvim_set_hl(0, "PiAnsii1________________", { fg = "#ff0000" })` survives until the next `ColorScheme`, at which point π re-applies the computed value. For a global look, override the semantic group the ANSI colour borrows from instead.

Inspect what a block actually uses with `:Inspect` over the coloured text, or list the generated groups with `:hi PiAnsi`.

## Attachments

| Group | Role |
| --- | --- |
| `PiAttachmentIcon` | Icon prefix in the attachments buffer |
| `PiAttachmentFilename` | Filename text in the attachments buffer |
| `PiAttachmentSize` | File size suffix in the attachments buffer (links to `Comment`) |

## Panels and layout

| Group | Role |
| --- | --- |
| `PiFloat` | `NormalFloat` for π float windows |
| `PiFloatBorder` | Border for π float windows |
| `PiChatHistoryWinbar` | Winbar background for the history panel (side layout) |
| `PiChatHistoryWinbarTitle` | Winbar title for the history panel (side layout) |
| `PiChatHistoryWorktree` | Git worktree badge (`󰙅 <name>`, with `*` when dirty/ahead) in the history title — winbar and float title. Only a linked worktree is badged; the `⚠` case (session cwd elsewhere and no glyph to show it — main checkout or a non-worktree directory) renders `PiStatusLineWarning` instead. |
| `PiChatHistoryBranch` | Git branch of the session's checkout in the history title, after the worktree badge — `󰘬 <branch>`, or `󰘬 <short sha>` for a detached `HEAD`. Never drawn outside a git repository. Dimmer than the worktree badge on purpose: the checkout stays put, the branch moves. The sub-session viewer's title shows the same badge as plain text (a float title carries no per-chunk highlight), so it does not use this group. |
| `PiChatPromptWinbar` | Winbar background for the prompt panel (side layout) |
| `PiChatPromptWinbarTitle` | Winbar title for the prompt panel (side layout) |
| `PiChatPromptWinbarAttentionTitle` | Winbar title for the prompt panel when attention is pending |
| `PiChatPromptWinbarBashTitle` | Winbar title for the prompt panel in direct bash mode |
| `PiChatAttachmentsWinbar` | Winbar background for the attachments panel (side layout) |
| `PiChatAttachmentsWinbarTitle` | Winbar title for the attachments panel (side layout) |
| `PiChatHistoryFloatTitle` | Float title for the history panel (float layout) |
| `PiChatPromptFloatTitle` | Float title for the prompt panel (float layout) |
| `PiChatPromptFloatAttentionTitle` | Float title for the prompt panel when attention is pending |
| `PiChatPromptFloatBashTitle` | Float title for the prompt panel in direct bash mode |
| `PiChatAttachmentsFloatTitle` | Float title for the attachments panel (float layout) |

## Zen mode

| Group | Role |
| --- | --- |
| `PiZen` | Background of the centered zen prompt window |
| `PiZenBackdrop` | Background of the dimmed zen backdrop |

## Dialogs

| Group | Role |
| --- | --- |
| `PiDialogTitle` | Dialog title bar |
| `PiAskHeader` | The [ask](ask.md) float's question header line and the chip of the current question; the fallback `ask · N questions` count row of an ask tool block in the history when there is no answer tree to render (no questions, or no answers) |
| `PiAskOption` | Option rows in the ask float (label plus the `> ` cursor marker) |
| `PiAskAnswer` | A question already answered: its `■` chip in the ask float, and its `✓` row in the ask tool block |
| `PiAskCancelled` | An ask that was cancelled (the float's cancelled state, the `⊘` row in the tool block, and every unanswered question row) |

## Diff review

| Group | Role |
| --- | --- |
| `PiDiffWinbar` | Winbar background for the diff review tab |
| `PiDiffWinbarCurrent` | `CURRENT:` label on the left pane winbar |
| `PiDiffWinbarProposed` | `PROPOSED:` label on the right pane winbar |
| `PiDiffWinbarHint` | Key hint text (`[<Leader>da=accept ...]`) on the winbar |
| `PiDiffReviewNote` | Sign and virtual text for line-level diff review notes |
| `PiDiffReviewFile` | File header in the `:PiDiff` float; `M` status letter in the `:PiDiff` file list |
| `PiDiffReviewHint` | Hint line (file count / key hints) in the `:PiDiff` file list |
| `PiDiffReviewWorktree` | Group header (branch · work tree path) in the `:PiDiff` file list |
| `PiDiffReviewFloatTitle` | Float title of the `:PiDiff` window |
| `PiDiffAddSign` / `PiDiffDeleteSign` | `A` / `D` status letters in the `:PiDiff` file list (same groups as inline diff signs) |

## Statusline

| Group | Role |
| --- | --- |
| `PiStatusLine` | Default highlight for statusline chunks |
| `PiStatusLineAttention` | Attention component highlight |
| `PiStatusLineWarning` | `warn`-threshold highlight for `context` / `cost` components |
| `PiStatusLineError` | `error`-threshold highlight for `context` / `cost` components |
| `PiLoopStatus` | Legacy statusline `loop` summary group (retained for compatibility; the current statusline emits `PiLoopRoundRunning`, `PiLoopRoundFailed`, `PiLoopRoundAborted`, `PiLoopRoundInterrupted`, `PiLoopCardMeta` or `PiLoopCardWarn` — see [Loop task views](#loop-task-views)) |
| `PiLoopStatusPaused` | Legacy statusline `loop` all-paused group (retained for compatibility; the current statusline emits `PiLoopCardWarn` when every loop is paused) |
| `PiThinkingOff` | Statusline thinking indicator: `off` level |
| `PiThinkingMinimal` | Statusline thinking indicator: `minimal` level |
| `PiThinkingLow` | Statusline thinking indicator: `low` level |
| `PiThinkingMedium` | Statusline thinking indicator: `medium` level |
| `PiThinkingHigh` | Statusline thinking indicator: `high` level |
| `PiThinkingXhigh` | Statusline thinking indicator: `xhigh` level |
| `PiThinkingMax` | Statusline thinking indicator: `max` level |

`PiThinkingOff`–`PiThinkingMax` colour the statusline thinking level words by default (`thinking.colored = true`), using a TokyoNight-derived palette: off `#565f89`, minimal `#7aa2f7`, low `#7dcfff`, medium `#73daca`, high `#e0af68`, xhigh `#ff9e64`, max `#f7768e`; high, xhigh and max are bold. The sub-session viewer footer uses the same labels. Set `thinking.colored = false` to render the word uncoloured, or override a level with `thinking.levels.<level>.hl`.

## Session stats

| Group | Role |
| --- | --- |
| `PiStatsBar` | Bar fill in the `:PiSessionStats` dashboard (per-model cost bars and the context bar below its warn threshold) |

The dashboard reuses `PiToolHeader` for its section headers, `Comment` for dimmed labels, and `PiStatusLineWarning` / `PiStatusLineError` for the context bar above the warn/error thresholds.

## Side panels

The shared container of the side panels (`:PiTodo`, `:PiTasks`, `:PiCompactions`, `:PiLoop` — rendered by `lua/pi/ui/panel_header.lua`).

| Group | Role |
| --- | --- |
| `PiPanelTitle` | The dimmed chrome of a side panel: the title line (`󰝖 Todo · 2/5 completed`, ` Tasks · 1 running · 2 finished`, `󰏗 Compactions · 3`), the optional keybinding hint line (`? help · q close`), the empty state's detail and key-cue lines (`ask, and I'll track it`, `q close`), and the legacy `no <noun>` placeholder (`:PiCompactions` still uses it). Dim by default (the comment colour, not bold) so the panel's own rows carry the emphasis. The empty state's **headline** is deliberately excluded: it carries no highlight and renders in the window's own text colour (`PiFloat` in a float, `Normal` in a side split), because it states content rather than chrome. |

## Sessions overview

| Group | Role |
| --- | --- |
| `PiSessionsListBusy` | Status dot while the agent is working (blinking yellow) |
| `PiSessionsListCompacting` | Status dot while the session is compacting |
| `PiSessionsListPending` | Pending placeholder while the display name is being fetched |
| `PiSessionsListSpinner` | Auto-title spinner while the backend generates a session name |
| `PiSessionsListDone` | Status dot when a turn finished while you were elsewhere (blinking green) |
| `PiSessionsListError` | Status dot when the last turn errored / the process died (blinking red) |
| `PiSessionsListExited` | Status dot for a dead process (steady error color) |
| `PiSessionsListIdle` | Status dot for an idle session |
| `PiSessionsListAsk` | The `󰆆` glyph of a session blocked on the [`ask`](ask.md) tool — steady, bold, and never the busy blink: this row is waiting for an answer, not working |
| `PiSessionsListDotDim` | Dim phase of blinking dots |
| `PiSessionsListCurrent` | Marks the current tab's own session dot in the agent color |
| `PiSessionsListFloatTitle` | Float title for the sessions list window |
| `PiSessionsListWorktree` | Worktree group header in `:PiSessions` (`󰙅 ▾ name · ~/path`, fold arrow included), the partition title in the `:PiResume` picker (`󰙅 name` for a linked worktree, the project name for the main checkout), and the `󰙅 name` badge in the sub-session viewer footer. The viewer's *title* badge is plain text like every float title, so it carries no highlight. |

## Background tasks panel

| Group | Role |
| --- | --- |
| `PiTasksListRunning` | Status dot of a running task (blinking; links to `DiagnosticInfo`) |
| `PiTasksListSpinner` | Braille spinner on running rows (links to `PiTasksListRunning`) |
| `PiTasksListSuccess` | Status dot of a completed task (dim `◌`; links to `DiagnosticOk`) |
| `PiTasksListFailure` | Status dot of a failed task (steady red `●`; links to `DiagnosticError`) |
| `PiTasksListStopped` | Status dot of a stopped task (dim `◌`; links to `DiagnosticWarn`) |
| `PiTasksListUnknown` | Status dot of a task whose exit nobody observed (dim `◌`; links to `DiagnosticWarn`) |
| `PiTasksListCurrent` | Window-local background marker under the status dot of every running row (cursorline background + bold) |
| `PiTasksListDotDim` | Dim phase of the running dot's blink, and the `id · status · duration` subtitle (links to `Comment`) |
| `PiTasksListFloatTitle` | Float title for the tasks panel window |
| `PiTasksPreviewMeta` | Dimmed metadata header of the preview float (command line stays Normal; the id/status/duration/output-path lines; links to `Comment`) |

## Loops panel

| Group | Role |
| --- | --- |
| `PiLoopsListRunning` | Status dot and braille spinner of a running loop row in the Loops panel (animated; links to `DiagnosticInfo`) |
| `PiLoopsListWaiting` | Status dot of a waiting/scheduled loop row (links to `DiagnosticInfo`) |
| `PiLoopsListPaused` | Status dot of a paused loop row (links to `DiagnosticWarn`) |
| `PiLoopsListFailure` | Failure dot and error summary of a loop with consecutive error turns (links to `DiagnosticError`) |
| `PiLoopsListDotDim` | Dim iteration `R<n>[/<m>]` and secondary summary text in the Loops panel (links to `Comment`) |
| `PiLoopsListCurrent` | Window-local background marker under the status dot of a running loop row in the Loops panel (cursorline background + bold) |
| `PiLoopsListFloatTitle` | Legacy Loops float-title group (retained for compatibility; the current panel shares `PiDialogTitle` through `Highlights.DIALOG_WINHIGHLIGHT`) |
| `PiLoopsPreviewMeta` | Legacy Loop preview metadata group (retained for compatibility; the current task UI has no preview float — details live in the Loop Console) |

## Loop task views

Chat loop task cards (`lua/pi/ui/loop_card.lua`), grouped loop rows in `:PiSessions`, the statusline `loop` component and the Loop Console (`:PiLoop console`) share one fixed vocabulary:

| Group | Role |
| --- | --- |
| `PiLoopCardTitle` | Task title on a chat loop card, console list row/detail header, loop prompt body and `:PiSessions` loop row title |
| `PiLoopCardMeta` | Card and loop-row metadata (`R<n>/<m>`, phase, elapsed/countdown), console detail metadata and statusline waiting/compact summaries |
| `PiLoopCardResult` | Neutral result/headline summary of a round and the selected round's headline in the console detail |
| `PiLoopCardError` | Failure/error summary and failed detail in a card, grouped loop row or console detail |
| `PiLoopCardWarn` | Paused/aborted/interrupted warning state in a card, grouped loop row, console list or statusline all-paused summary |
| `PiLoopCardMuted` | Muted notes and hints (`<CR> expand`, ledger-truncated hint, unknown state) |
| `PiLoopRoundRunning` | Running round outcome glyph/label (`↻`, or an animated Braille spinner frame in the Loop Console; links to `DiagnosticInfo`) in statusline, cards, `:PiSessions` and console |
| `PiLoopRoundSuccess` | Completed round outcome (`✓`/`⏵`; links to `DiagnosticOk`) in statusline, `:PiSessions`, console and ok event rows |
| `PiLoopRoundFailed` | Failed round outcome (`✗`; links to `DiagnosticError`) in statusline, `:PiSessions` and console |
| `PiLoopRoundAborted` | Aborted round outcome (`⚠`/`⏹`; links to `DiagnosticWarn`) in statusline, `:PiSessions` and console |
| `PiLoopRoundInterrupted` | Interrupted/stale-running round outcome (`⚠`/`⊘`, warning hue italic) in statusline, `:PiSessions` and console |
| `PiLoopConsoleFloatTitle` | Loop Console float window title (via `LOOP_CONSOLE_WINHIGHLIGHT`'s `FloatTitle` slot) — distinct from `PiLoopConsoleTitle`, which styles the in-buffer header row |
| `PiLoopConsoleTitle` | Loop Console header (`Loop Console · <session>`) and empty-state headline (in-buffer header row; the float's window title is `PiLoopConsoleFloatTitle`) |
| `PiLoopConsoleMuted` | Loop Console chrome, column separator, hints, footer and secondary detail |
| `PiLoopConsoleSection` | Loop Console group headings (`Running`, `Waiting · Paused`, `Closed`, `task`, `rounds`, `activity`) |
| `PiLoopConsoleSelected` | Selection bar on the selected console task row, confined to the left list column (never the detail pane), or the selected-round slot marker (cursorline background + bold; reverse fallback) |
| `PiLoopConsoleError` | Error detail in the Loop Console (`error:` line and failed-round detail) |

## Goal panel

| Group | Role |
| --- | --- |
| `PiGoalStatus` | Active goal status and `continue` verdicts in the Goal panel, and the active statusline `goal` component (from `DiagnosticInfo`) |
| `PiGoalStatusPaused` | Paused goal status in the Goal panel and the paused statusline `goal` component (`⏸`) (from `DiagnosticWarn`) |
| `PiGoalAchieved` | Achieved goal status and `done` verdicts in the Goal panel, and the statusline `◎ done` (from `DiagnosticOk`) |
| `PiGoalBlocked` | Blocked goal status and `blocked` verdicts in the Goal panel, and the statusline `◎ blocked` (from `DiagnosticError`) |
| `PiGoalSection` | Dimmed field labels in the Goal panel — status, objective, done when, verify command, turns, evaluator usage, latest verdict fields and history labels (from `Comment`) |

The Goal panel reuses `PiPanelTitle` for its panel chrome (the title line, and the empty-state detail / `? help · q close` hint shown only while no goal is listed).

## Goal form

| Group | Role |
| --- | --- |
| `PiGoalFormTitle` | Float title (`Edit goal`) of the Goal form window |
| `PiGoalFormLabel` | Label column (`Objective:`, `Done when:`, `Turns:`, `Verify:`) of the form rows |
| `PiGoalFormValue` | Value column of the form rows and the `Save goal` action label |
| `PiGoalFormHint` | Hint/example line for the selected row and the key-hint line |
| `PiGoalFormSelected` | Line background of the selected row in the form |
| `PiGoalFormError` | Validation/submit error line in the form |

The Goal form's float window uses `PiGoalFormTitle` as its `FloatTitle`.

## Loop Builder

| Group | Role |
| --- | --- |
| `PiLoopFormTitle` | Float title (`Loop Builder`) of the Loop Builder form window |
| `PiLoopFormLabel` | Label column (`Schedule:`, `Interval:`, …) of the form rows |
| `PiLoopFormValue` | Value column of the form rows and the `Start loop` action label |
| `PiLoopFormHint` | Hint/example line for the selected field and the key-hint line |
| `PiLoopFormSelected` | Line background of the selected row in the form |
| `PiLoopFormError` | Validation/start error line in the form |
| `PiLoopFormSummary` | One-line summary of the options that will start |

## Sub-session viewer

| Group | Role |
| --- | --- |
| `PiTodoDone` | Completed (`✓`) todo row / footer summary chunk in the sub-session viewer's todo display, and the `:PiTodo` panel's empty-state detail when the cleared list had every item finished (links to `DiagnosticOk`) |
| `PiTodoInProgress` | In-progress (`◐`) todo row / footer summary chunk in the sub-session viewer's todo display (links to `DiagnosticWarn`) |
| `PiTodoPending` | Pending (`○`) todo row / footer summary chunk in the sub-session viewer's todo display (links to `Comment`) |
