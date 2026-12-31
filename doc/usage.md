# Usage

This page walks through how `pi2.nvim` actually works in practice. Each subsection is independent — jump straight to what you need.

- [Chat & layouts](#chat--layouts)
- [Prompt](#prompt)
- [Aborting with double `<Esc>`](#aborting-with-double-esc)
- [Direct bash mode (`!`)](#direct-bash-mode-)
- [Background tasks](#background-tasks)
- [Loops](#loops)
- [Prompt history](#prompt-history)
- [Draft persistence](#draft-persistence)
- [Mentions](#mentions)
- [Dynamic mentions](#dynamic-mentions)
- [Slash commands](#slash-commands)
- [Completion](#completion)
- [Attachments](#attachments)
- [Zen mode](#zen-mode)
- [Statusline](#statusline)
- [Navigation](#navigation)
- [Quickfix](#quickfix)
- [Tool blocks](#tool-blocks)
- [Todo list](#todo-list)
- [Models](#models)
- [Thinking](#thinking)
- [Markdown rendering](#markdown-rendering)
- [Buffer reload](#buffer-reload)
- [Startup block](#startup-block)

Related pages: [Sessions](sessions.md) · [Diff review](diff-review.md) · [Attention & dialogs](attention.md) · [Extensions](extensions.md) · [Configuration](configuration.md) · [Keymaps](keymaps.md)

## Chat & layouts

The chat is rendered in one of two layouts.

**Floating window** opens π as a centered floating window over the editor. Good for the parts of the workflow where the conversation _is_ the work — planning, brainstorming, debugging out loud, writing specs — and you don't need the code visible at the same time. Having the chat comfortably wide and centered is much easier on your neck than spending forty minutes craned toward a side panel on the right.

**Side panel** opens π in a side layout: a three-column workspace inside the tab, with the chat column in the middle and optional left/right columns for the side panels. The agent owns the tab by default (`layout.side.full_tab = "always"`), so it gets the full width and the buffer that was there comes back when the agent hides. Good for the parts of the workflow where the code _is_ the subject of the conversation — exploring an unfamiliar codebase, doing a review, asking targeted questions about specific files or regions, pulling things into the chat with `@mentions`. You look at the code when you want it: `gf` on a path opens the file in its own tab and `:q` puts you back in the agent's, `:PiDiff` reviews what the session changed. Set `layout.side.full_tab = "never"` for the split, with the chat on one side and your file on the other, when one file should stay in view the whole time.

Pick a default with `layout.default = "side" | "float"`, or override per-invocation with `:Pi layout=side` / `:Pi layout=float`. Side dimensions live under `layout.side` (`position` is `"left"` or `"right"` and `width` the chat column size, both used when the layout stays a split); float dimensions live under `layout.float` (`width`, `height`, `border`). Both `side` and `float` also accept a function returning the table, which lets you compute size based on screen dimensions or other state at open time.

The side layout is organised as **three columns**: the chat column in the middle, with an optional left and right column for the side panels. Each panel picks its column with its own `position` (`sessions_list.position`, `tasks_panel.position`, `todo.panel.position`), and the first panel of a column — stacking order sessions → tasks → todo — owns that column's `width`, so `sessions_list.width` sizes the left column and `tasks_panel.width` the right one. Out of the box the sessions list lives on the left and the tasks and todo panels share the right column (tasks above the todo checklist). A column exists only while a panel holds it, and closing the last panel gives its width back to the chat column. `"top"`/`"bottom"` keep working as legacy horizontal rows (their `height` sizes the row), but they are not part of the three-column layout and a full-tab session moves such a panel into the left column instead.

**Taking over the tab.** `layout.side.full_tab` defaults to `"always"`: the tab you are in becomes the agent's workspace, and the whole width is the agent's — the sessions list, the chat column and the side panels are its only windows. This is what `<leader>ap` means now: *show me the agent here*, and pressing it again returns you to your file. The taken-over window is **borrowed**, not destroyed: `:PiToggleChat` or `:PiStop` hands it back with its buffer, cursor and window options, and the next toggle borrows it again. A tab with **several windows** is never taken over — π² opens a new tab for the session rather than destroying a split you built.

`"auto"` is the narrower mode: it takes over only a tab whose single window shows an **unnamed, unmodified** buffer — a `:tabnew` window, or a plugin start screen such as NvChad's `nvdash` (a `nofile` buffer with no name) — so opening π from your editor's start screen works too, while a tab that shows a file keeps the split layout. `"never"` always keeps that split: your file on one side, the chat on the other, the chat column sized by `layout.side.width`.

In a taken-over tab `layout.side.width` is ignored: the chat column is the one flexible column, absorbing whatever the side columns leave, while the side columns shrink proportionally (never more than 40 % of the editor width) so the chat column keeps at least 40 columns. Nothing ever takes width from that column — [viewing a file](#open-file-under-cursor) opens it in its own tab.

A second start flag selects the *workspace*: `:Pi worktree=<name>` / `:PiNewTab worktree=<name>` opens a **fresh** conversation in a managed worktree (`<repo>/.worktrees/<name>`, see [Worktrees](worktrees.md)). A name that does not exist yet is **created** (a fresh conversation — use `pi.worktree_fork()` from Lua when the current conversation should be carried along); an existing checkout is opened as it stands, never reset. `worktree=` names complete in both commands. `:PiNewTab` always opens a new tab; `:Pi` uses the current tab and refuses while it already runs a session (the message points at `:PiNewTab`), and that check runs **before** any creation, so a taken tab never leaves an empty checkout behind. `:PiContinue` / `:PiResume` reject the flag, because they pick their own workspace.

Each chat contains three panels:

| Panel | Filetype | Role |
| --- | --- | --- |
| `history` | `pi-chat-history` | Rendered conversation: messages, tools, diffs, thinking blocks. Read-only. |
| `prompt` | `pi-chat-prompt` | Where you type the next message. Multi-line buffer. |
| `attachments` | `pi-chat-attachments` | Pending image attachments queued for the next message. |

The filetype names are stable — you can target them from your own `FileType` autocmds (see [Keymaps](keymaps.md) for an example). Input and info dialog buffers use the stable `pi-dialog` filetype, so completion plugins can be disabled there without affecting the prompt; the [ask](ask.md) questionnaire float uses `pi-ask`.

Use `:PiToggleLayout` to swap `side` ↔ `float` without losing the conversation, and `:PiToggleChat` to hide and re-show the whole π UI of the tab — the chat windows plus the side panels (`:PiSessions`, `:PiTasks`, `:PiTodo`, `:PiCompactions`). The panels that were open when it hid are reopened on the next toggle, while a panel you had already closed stays closed; with no session in the tab the toggle still closes the panels it can see. Neither command stops the agent. To actually shut down the underlying `pi --mode rpc` process for the current tab, use `:PiStop`.

Each panel has a winbar with a title controlled by `panels.<panel>.title` (a string; defaults: `π`, `prompt`, `attached`). In side layout, the winbar can be disabled per-panel with `layout.side.panels.<panel>.winbar = false`. Separately, `panels.<panel>.name = function(tab_id) return ... end` lets you compute the underlying buffer name per tab — useful for distinguishing multiple π conversations in `:buffers`, statuslines, or tab bars. The prompt panel has an extra `panels.prompt.bash_title`: while the prompt text starts with `!` (direct bash mode, see below), the prompt title switches to this string and is drawn with the `PiChatPromptWinbarBashTitle` / `PiChatPromptFloatBashTitle` highlight groups (a distinct foreground color, derived from `WarningMsg` by default) so it's obvious you're about to run a shell command rather than message the agent.

### Git branch in the title

The history title names the checkout the session runs in (`󰙅 <worktree>`, see [Worktrees](worktrees.md#where-you-see-it)) and the **git branch** that checkout is on: `π 󰙅 fix-auth 󰘬 feat/login-ui`. The branch is the one identity chunk a plain session gets too — `π 󰘬 main` — because the worktree badge is deliberately blank in the repository's main checkout. A detached `HEAD` shows the **short sha** (`󰘬 3db087b`) instead of a branch name: `pi.worktree_new()` detaches by default, so that is what a fresh worktree session shows until `pi.worktree_branch()` puts it on a branch.

Nothing is drawn outside a git repository — no placeholder, exactly as every other frontend treats that case. The branch belongs to the **session's** checkout, so two tabs in two worktrees each show their own, and a sub-session opened in another checkout shows that one.

The value is derived, never stored: π reads `<git_dir>/HEAD` (one small file read through the same cached, subprocess-free detection the worktree badge uses), which is why it costs nothing on the render path. It follows a `git checkout` — the agent's own, from a bash tool, or one you run in a terminal next to the editor — through a filesystem watch on that `HEAD`, with one re-read at each turn end as the fallback for filesystems that cannot be watched (network mounts, some WSL setups). There is no polling and no `git` process.

Draw the two chunks with `PiChatHistoryWorktree` and `PiChatHistoryBranch`; the `⚠` divergence case keeps `PiStatusLineWarning`.


### Turn completion marker

When a turn ends, π leaves **one** marker as inline virtual text at the end of the last response line instead of opening a new line — the run's duration, `· 12s` (or `· 1m 04s` past a minute), in the muted `PiBusyTime` color. A run whose stream lasted under a second gets no marker at all — unless it has a rate worth printing, which justifies the marker on its own (`· <1s · 250 tok/s`): a fast answer with real content is exactly the case where the duration says nothing and the speed says everything.

When the last line has no room for inline virtual text (a long final line in a narrow window) the marker becomes one standalone line instead — `<verb> in 3s · 58 tok/s`, keeping the same verb and the same figures.

The marker also carries the run's **generation speed**, `· 58 tok/s`: the output tokens the model produced over the time it spent producing them. pi reports no throughput, so π measures it itself — each assistant message's `usage.output` (authoritative, from `message_end`) divided by that message's **decode window**, i.e. its first streamed delta to its `message_end`. Tool execution between the messages of one run is therefore never charged to the model, and the time to the first token is excluded, so the number is a decode rate rather than tokens per wall-clock second. A run that answers in several assistant messages (a tool loop) sums both sides before dividing; a retry or a post-compaction start begins a fresh measurement.

It prints nothing when a number would say nothing: a provider that reports no `usage.output` (some endpoints only report usage for non-streamed responses), an aborted or errored turn, a message that streamed no content, fewer than **20** output tokens for the whole run (`TurnRate.MIN_TOKENS` — a rate measured over a handful of tokens is sampling noise, not a measurement), and any rate under `1 tok/s`. The marker is written only for turns that streamed in this Neovim — a transcript loaded from a session file carries no live clock, so a resumed conversation shows neither durations nor rates. Set `turn_stats = false` in `setup()` to keep the duration and drop the rate.

### User message alignment

Your own messages are flush left like everything else. `user_message_align = "right"` turns each of them into a **box** on the right edge of the history window, so a conversation reads the way a chat app does:

```
                  󰇅 Nov 25 2026, 14:32
                  can you check why the reaper
                  test is flaky?
```

The box is as wide as its own widest line — the label included, it is the box's header — inside two bounds. At most `user_message_max_width`: a fraction of the history width (default `0.75`), a column count if you give it a number above `1`, or `0` for no cap. At least `user_message_min_width` columns (default `24`, `0` = let the content decide). The defaults come from the usual reading measure — 45–75 characters per line is where prose reads best, and 75% of the shipped 80-column side layout is ~58 columns — while the floor keeps a two-word message from collapsing into a sliver, and lifts a cap that would fall below it.

The text is **left-aligned inside the box**: every row starts on one left column and the widest of them ends on the right edge. When the floor is what set the width (a short message), no row reaches the edge — the box is right-aligned, its contents are not, exactly like a short chat bubble. A body line wider than the cap **word-wraps** to it. The label is a floor rather than a target: a timestamp plus a steer/follow-up tag wider than the cap widens the box instead of being cut.

`"left"` is the default and renders exactly as before. Both bounds only apply to `"right"`.

Neovim cannot right-align a *buffer* line: the only right-anchored text it draws is virtual text, which cannot hold selectable body lines with their highlights, and a soft-wrapped line restarts its continuation at column 0. The alignment is therefore written into the buffer as padding, which you can see in four places:

- A message line wider than the box is **word-wrapped** into several real buffer lines, every one of them starting on the box's left column (the same reason error and tool output are hard-wrapped: a soft-wrapped continuation would escape to the left edge and split the box apart). A single word wider than the box is broken at the width — there is no space to break at.
- The padding, and a fractional cap, are width-dependent, so every right-aligned box is **re-laid out when the history window changes width** — a split resize, `:PiToggleLayout`, zen mode, or reopening the chat. This costs nothing at rest: the tracking is created with the first right-aligned box and does no work while the width is unchanged.
- `gy` / `:PiCopy` still copy **the text you wrote**, never the padded or wrapped rows (the same source-text contract as the left default).
- The box keeps a one-column right margin, so a padded row can never wrap into a phantom continuation line.

Alignment and both bounds are decided when a message is rendered, so switching the option or changing a bound mid-session changes the messages that arrive after the change; the ones already in the history keep the layout they were drawn with until the next re-render (a resize, a layout toggle, or reopening the chat).

## Prompt

The prompt buffer (`pi-chat-prompt`) is a regular multi-line buffer where you compose the next message. It clears itself after each submission, but its contents are preserved across `:PiToggleChat`, layout toggles, and tab switches — the buffer lives with the session. The window auto-resizes to fit its content (between 5 and 15 rows) while you type.

Three buffer-local mappings control submission:

| Key | Mode | Action |
| --- | --- | --- |
| `<CR>` | normal, insert | Submit the prompt |
| `<A-CR>` | normal, insert | Submit as a follow-up |
| `<S-CR>` | insert | Insert a newline |

> [!NOTE]
> These keys are currently hardcoded. If you'd like them to be configurable, please open an issue.

`<Tab>` in the prompt buffer cycles the current model's thinking level, in both insert and normal mode;
inserting a literal `\t` there is intentionally no longer possible. It is configured by
`prompt.keys.cycle_thinking` (default `"<Tab>"`, accepts key specs, `false` disables it). When a
completion popup (e.g. blink.cmp) is open, the completion engine can still use `<Tab>` to select
candidates; with the menu closed, `<Tab>` cycles the thinking level. See [Thinking → Thinking levels](#thinking-levels).

Pasting into the prompt turns those same newlines into buffer lines even when the terminal encoded them as Kitty CSI-u / xterm modifyOtherKeys (`^[[106;5u` for Ctrl+J, `^[[13;2u` for Shift+Enter) instead of a raw LF. Plain `\n` pastes are unchanged. `<CR>` still submits; use `<S-CR>` (or `<C-j>`) to type a newline.

When the agent is **idle**, `<CR>` and `<A-CR>` behave identically — they both send a regular prompt and start a new turn.

When the agent is **streaming**, the two diverge. Both options queue your message rather than sending it straight to the LLM — the difference is _when_ the queued message is fed back in:

- `<CR>` sends a **steer**. The agent finishes whatever tool calls are currently in flight, and your message is delivered just before the next LLM call. The agent doesn't stop mid-tool-call, but it also doesn't finish the whole task before reading you. Use it when you want to redirect the agent at the earliest possible boundary — e.g. you've spotted that it's going down the wrong path and want to correct course as soon as the current step lands.
- `<A-CR>` sends a **follow-up**. The message waits until the agent has fully finished the current turn (no more tool calls, no pending steers) and is then delivered as the next message. Use it when you want to add something for the agent to address _after_ it's done with the current work, without interrupting the flow.

Both queued messages are rendered in the history with distinct labels (`labels.steer_message` and `labels.follow_up_message`) so you can tell them apart later. The same icon stays on the message after delivery — a subdued mark (`PiSteerDelivered` / `PiFollowUpDelivered`) appended to the user-message label line, next to the timestamp — so you can still tell how a past message entered the conversation. pi's `disposition` response tells π whether a submitted steer/follow-up was actually queued (`queued`) or consumed/handled immediately; in the latter case the pending entry is dropped and the message, if it arrives at all, renders as an ordinary user message.

> [!NOTE]
> The delivered tag is derived from the live event stream, not from the session transcript: pi does not record whether a user message was a steer, a follow-up, or a regular prompt. Resuming a session (`:PiResume`, `:PiContinue`, or a compaction rebuild) therefore loses these tags on replayed messages — after a resume, old steer/follow-up messages render like regular user messages.

### Deleting queued messages

Queued messages render as real lines at the bottom of the history buffer (below a blank margin line, with the steer/follow-up label), so the cursor can rest on them.

With the cursor on a queued message in the history buffer, press `dd`. π removes just that message — from pi's queue too (via `clear_queue`, then re-enqueueing the survivors in their original order and type, with attachments intact). The deleted text lands in the unnamed register, so you can paste it back with `p`; it's also in the prompt history, so `<Up>`/`<C-p>` in the prompt recalls it for editing and resubmission. Messages held locally during compaction (not yet sent to pi) are removed locally only. Deleting a queued message requires **pi 1.1.0**; older pi warns and leaves the queue untouched (`:checkhealth pi` reports the version).

### Copying messages

`gy` in the history buffer copies the **source** text of what the cursor is on: a user or assistant message, a tool block's body, a direct `!` bash block, a thinking block, or a compaction summary. `[count]gy` copies that many consecutive messages (`3gy`). The key is configurable (`copy.key`, default `"gy"` — see [Configuration](configuration.md)), so you can move it or bind several keys; `gy` is deliberately *not* a yank alias, because `yy` must keep doing what it does in every other buffer.

In **visual mode** the same key copies the selected line range, with the `:PiCopy` semantics below — whole messages give their source text, anything else the rendered lines — and ends the selection like a real yank.

It copies the source, not the buffer rows, because the rows are a rendering: markdown tables are drawn as box art, a user body carries a two-space indent, an unclosed fence is auto-closed and a **collapsed** tool block keeps only its tail. A tool block is the more specific target — with the cursor on one, `gy` copies its body (the complete saved body even while collapsed) instead of the assistant prose around it.

The write behaves like a Vim yank, so the usual habits work: `"` and `0` are both filled (`"0p` after a later yank still pastes the message), a register prefix is honoured (`"agy`), and `*`/`+` are mirrored when `'clipboard'` contains `unnamed`/`unnamedplus`.

`yy` itself is **not** remapped: it stays vim's yank on the history buffer exactly as in any other buffer (the visible line, `[count]` lines), so the most reflexive motion in the editor never disagrees with what is on screen. The `y` operator is untouched too: `y{motion}`, `V`+`y` and `"ay` keep their normal meaning. For an arbitrary range use `:PiCopy`, which needs no mapping of its own:

- select lines in the history buffer and run `:'<,'>PiCopy` (or `v` then `:` — Vim fills the range for you);
- a range that lines up with message boundaries copies the **source** text of those messages, joined by a blank line;
- anything else copies the rendered lines and says so in the notification, because a partial selection has no source equivalent (a box-drawn table row, a folded tool tail).

`:PiCopy!` writes the clipboard register (`+`) as well as `"`/`0`, the same escaping hatch as the compaction panel's `y` for a build without a clipboard provider. Like `dd`, both paths require an active session and the history buffer as the current buffer.

### Queue delivery modes

By default pi delivers one queued steer per turn boundary (`one-at-a-time`) — a burst of steers is folded in one at a time. `:PiSteeringMode [mode]` (Lua: `pi.set_steering_mode(mode)`) switches steering delivery to `all` (every queued steer is delivered together after the current tool calls finish) or back to `one-at-a-time`. `:PiFollowUpMode [mode]` (Lua: `pi.set_follow_up_mode(mode)`) does the same for follow-up messages. With no argument, both commands cycle to the other mode; with an argument they set that mode. The mode is per-session backend state — it applies to the current tab's session and does not cascade to sub-sessions. See [Queue modes](api.md#queue-modes) for details.

## Aborting with double `<Esc>`

While the agent is **streaming** or **auto-retrying** (statusline shows "Retrying…" — the backoff window after a failed LLM call), pressing `<Esc>` twice in quick succession aborts — the same as `:PiAbort` / `pi.abort()`. During a retry the second `<Esc>` sends the precise `abort_retry` RPC command, which only cancels the backoff; the retry is cancelled and the failed turn ends instead of being retried. The first `<Esc>` arms the gesture and shows a hint in the **statusline center** (temporarily replacing the busy spinner there) — so it stays visible instead of flashing by like a command-line message. The second `<Esc>`, within `abort.timeout` milliseconds, actually aborts. If you don't press a second `<Esc>` in time, the gesture disarms itself and the hint disappears. This works from both insert and normal mode on the prompt buffer, and from normal mode on the history buffer.

The same gesture applies while a **compaction** is running (`Compacting…` in the statusline): two `<Esc>` presses cancel it, exactly like `:PiCompactAbort` / `pi.compact_abort()` — a compaction is a paid summarisation call, so one stray `<Esc>` must not throw it away. A cancelled compaction is **not** a failure: the chat shows a neutral `Compaction cancelled` notice (no error block, no error notification), and the compaction record keeps `aborted` so the [timeline](usage.md#compaction-timeline-picompactions) can tell the two apart.

When a turn is aborted (by double-`<Esc>`, `:PiAbort`, or `pi.abort()`), the statusline center briefly shows an **Aborted** confirmation (`PiAborted` highlight) for about two seconds, and the completion marker left in the history (`· aborted`, see [Turn completion marker](#turn-completion-marker)) uses that same prominent highlight rather than the muted busy color — so it's obvious the turn was cancelled.

Aborting while the tab is viewing a [sub-session](sessions.md#sub-sessions) interrupts only that child (plus any sub-sessions the child itself spawned) — the abort is **not** forwarded to the parent, so the parent's own turn and the sibling children keep running, and the child's RPC process stays alive for reuse or new prompts. The parent is still woken through bookkeeping: the child's pending batch items are settled immediately as `cancelled`, so a parent blocked in `wait_subagents` returns right away instead of hanging until `subagent.batch_timeout_ms` — even if the child was already idle and would emit no further agent events. Run the abort on the parent instead and it cascades: the parent's turn, all of its sub-sessions, and their batches are interrupted together, with a child that already received its task keeping its process, while one still spawning is reclaimed.

When the agent is **idle**, `<Esc>` keeps its normal behavior (leaves insert mode) and the gesture is inert — no hint, no abort.

Controlled by the `abort` config:

```lua
require("pi").setup({
    abort = {
        enabled = true, -- set false to disable double-<Esc> abort entirely
        timeout = 1500, -- ms window for the second <Esc> to count
        message = "Press <Esc> again to abort", -- hint shown in the statusline center on the first <Esc>
    },
})
```

## Direct bash mode (`!`)

You can run a shell command straight from the prompt by prefixing it with `!` — e.g. `!ls -la` or `!git status`. The command is executed immediately by the agent backend (via the RPC `bash` command), its output streams into the chat as it arrives, and the result is added to the LLM context on the **next** prompt (so the model can see what you just ran). It runs independently of the agent's streaming state — you can fire a `!` command even while a turn is in progress.

While the prompt text starts with `!` (leading whitespace is ignored), the prompt panel's title switches to `panels.prompt.bash_title` (default `"bash"`) and is drawn in a distinct foreground color, so you can tell at a glance that `<CR>` will run a shell command instead of messaging the agent. Removing the leading `!` switches the title back. In float layout the same switch applies to the prompt window's border title and `winhighlight`.

A few details:

- `!!command` runs the command but **excludes** its output from the LLM context — handy for noisy or private output you don't want the model to see. The block renders dimmer to mark it as excluded.
- Output streams live into a collapsible block (`▾ $ <command>` header, indented output, fold with `<Tab>` like any other block). Multi-line commands show each line under the header. Non-zero exit codes render as `(exit N)`, cancellations as `(cancelled)`, and truncated output notes the full-output temp path — put the cursor on that notice and press `gf` (or call [`pi.goto_file_under_cursor()`](#open-file-under-cursor)) to open the full output.
- Only one direct bash command can run at a time. Submitting another while one is running is rejected with a warning (press `<Esc>` to cancel the running one first).
- A single `<Esc>` (in either insert or normal mode on the prompt) cancels a running `!` command — the same as `:PiAbortBash` / `pi.abort_bash()`. This is separate from the double-`<Esc>` agent abort above: `<Esc>` cancels a bash command when one is running, and arms the double-`<Esc>` agent abort when the agent is streaming.
- `!` commands are recorded in the prompt history, so `<C-p>` / `<Up>` recalls them like normal prompts.

## Background tasks

Long-running shell commands — dev servers, watchers, long builds, slow test suites — don't have to block the conversation. With the bundled [`bg-tasks` extension](extensions.md#bundled-background-tasks-extension-extensionsbg-tasksts) loaded, both the agent and you can start bash commands that run in the background while everything else keeps moving.

> [!NOTE]
> `bg-tasks.ts` is injected into the RPC process automatically (like the other bundled extensions). It requires pi **0.85.1+** — on older versions the extension fails to load, pi logs the error, and bash falls back to stock behavior with the `:PiTasks` panel staying empty (`:checkhealth pi` reports the version floor). To opt out entirely, pass `--no-extensions` via `cli.args`.

### From the agent

The extension overrides the built-in `bash` tool with two extra optional parameters, `run_in_background` and `deadline_ms`, and registers four companion tools: `wait_task`, `stop_task`, `list_tasks` and `task_input`. Every command — background or not — spawns detached with stdout/stderr streamed into `pi-bash-<taskId>.log` in the system temp directory (the same naming convention pi uses for its truncated-output spill files); only the *attach window* differs.

**Foreground (default)** stays attached for `timeout` — default 2 minutes, clamped to 1s…10min — so a quick command behaves exactly like stock bash: its output comes back as the tool result with pi's usual 50 KiB / 2000-line truncation, and a non-zero exit as `Command exited with code N`. A command that **outlives its window is not killed**: it keeps running as a background task and the tool returns `[still running]` with the task id and the output so far. Abort (Esc) still kills the process group and returns `[cancelled]`. The log of a command that finished inside its window is removed unless the truncation footer points at it.

**Background (`run_in_background: true`)** — the intended use: dev servers, file watchers, long builds, test suites that take minutes — returns immediately with a task id and the output file path; `timeout` does not apply. The row appears in `:PiTasks` at that moment. Its **stdin stays open** (`task_input`, below); a foreground command keeps stock behaviour instead — stdin is not connected — and a foreground command that outlives its window and detaches therefore has no stdin either.

**Deadline check-in and the lifetime note.** `timeout` is the attach window, not a deadline, so a background task that never exits used to leave the agent uninformed forever. Two **notify-only** timers fix that, and neither ever kills anything. `deadline_ms` (clamped to 0.5 s…24 h) arms when a task becomes a background task — `run_in_background: true`, or a foreground command that outlives its attach window and detaches (there `timeout` was the attach window, so only the lifetime note is armed) — and on expiry sends **one** check-in: `status="running"`, `check_in="deadline"`, the elapsed time and the last 20 lines / 2 KiB of output, after which the command keeps running. Every background task (the `&` prefix path included) also gets **one** advisory lifetime note when it outlives `DEFAULT_MAX_LIFETIME_MS` (24 h, or `PI_BG_TASK_MAX_LIFETIME_MS` in the backend process's environment, milliseconds), saying it is still running, that it is **not** being killed, and that `stop_task` ends it. Each timer fires at most once and is cleared when the task exits. Check-ins are advisory and best-effort — outside the exit report's exactly-once delivery — so the model may be nudged mid-wait and still receive the normal exit report exactly once.

**Waiting.** `wait_task(task_id, timeout_ms?, until?)` — default 120 s, max 30 min — blocks until the process exits and returns its output. It is event-driven, so a task that finishes in 3 seconds returns in 3 seconds; its deadline does **not** kill the process, and the `[still running]` result says explicitly that this is not a failure. The three outcomes the agent is taught instead of `sleep`: if it has other work, do that; if this result is all that is left, **end its turn** (that is called out as the correct move, not as giving up — the wake report starts a new turn); if it truly must block, call `wait_task`. A completion is delivered exactly once **through a durable channel** — a boundary entry, a wake message or a tool result: a call attached at exit claims it and the wake report is suppressed, so a waited-on task produces no duplicate. A claim is not a delivery though — aborting the `wait_task` before it returns leaves the report pending, and the next turn receives it instead of losing it. Nor is a send: a report is only `confirmed` when its exact text is seen in the request about to go out, or — for a report only the `context` fallback could carry — when the turn that injection was added to finishes with outcome `completed`. An injection is not durable either, so a report whose only carrier was a **failed request** may be injected into up to `1 + retry.maxRetries` attempts (four with pi's default of three retries; each request that fails after the injection takes the text with it), and a **non-aborted** run that settles **without a completed turn** re-arms it as a persisted message delivered by that settle — at most three times per report, so a provider that keeps producing fresh runs cannot wake the agent forever; past that cap the report still rides the `context` fallback on the next user turn. A failed request can delay a report, never lose it.

**Waiting for a line instead of an exit (`until`).** The optional third argument changes *what* you wait for: `until` is a **literal substring** of the task's output (case-sensitive, **no regex** — a model-supplied pattern never reaches a regex engine), capped at 512 characters, with a blank needle refused. The match is satisfied the moment that text appears **anywhere** in the task's output, scanned from the very start of the log every 250 ms, so a line a command printed minutes ago matches on the first round instead of only once it scrolls into a tail. A hit returns immediately and is **not** a result: the process keeps running, the wait's claim on the exit is released without consuming it, and the exit report therefore still arrives exactly once afterwards. That gives four outcomes — it **matched**, the process **exited** first (the result then says whether the pattern ever appeared), your own wait window ran out (`[still running]`, again without killing anything), or the call was **aborted**. The uses are the ones `sleep` cannot express: wait for `listening on` before the first request, for a build to reach a phase, for a REPL or an interactive prompt to be ready — and `task_input` the answer instead of polling the log file. One call watches **one** pattern: no regex, no multi-condition, no port or health probe, and nothing wakes an idle agent on a match (see [the extension's known limitations](extensions.md#bundled-background-tasks-extension-extensionsbg-tasksts)).

**Stopping and listing.** `stop_task(task_id, timeout_ms?)` ends a task the agent no longer needs — a stale dev server holding its port, a watcher for a file that is already fixed. It SIGTERMs the task's **process group**, so `npm run dev`'s `node` child dies with the shell instead of surviving as an orphan, and escalates to SIGKILL when the task has not exited within the grace window (`timeout_ms`, default 5 s, 0.5 s…30 s). The stop's own tool result reports the terminal state, so it never also arrives as a wake report. `list_tasks(include_finished?)` lists this process's tasks — running by default; with `include_finished: true` also the ones that already exited — with id, state, elapsed time, command and output file, so the agent can recover an id it no longer has in front of it. In the chat that block is one row per task, command first — `npm run dev · b3f2a1 · running, stdin open · 1m04s` — the way `wait_task` names the task it waits on, because a column of ids tells a reader nothing about what is (or was) running; the model-facing text (id first, plus the output file) is unchanged, and a result replayed from a transcript written before the rows existed still renders that text.

**Surviving a reload or a crash.** The task table outlives the process that built it, and the **session transcript is the only place it is written**: every transition already lands there as a `pi2_bg_task` entry, so `session_start` folds those entries back into the table — no extra file, nothing to keep in sync. A record still marked running is **adopted** when its pid is alive **and** is still the same process: the identity check is the pid's start time, recorded when the task was spawned (`pidStartTime`), because the kernel recycles pids and the command line is not identity either — a shell execs the last command of its `-c` script, so a recorded `sh -c '… sleep 900'` is a live `sleep 900`. A record without that fingerprint (written by an older pi) is treated as unverifiable rather than guessed at. An adopted task is polled (there is no exit event left to fire) so `wait_task`, `stop_task`, `task_input` and `list_tasks` keep working on an id nobody remembers starting; its row reappears in `:PiTasks`. One `[SYSTEM NOTIFICATION …]` message says what was found. The **frontend folds the same entries** when it replays a session — live as `entry_appended`, and on resume from ONE `pi2_bg_tasks_snapshot` digest the extension appends at `session_start`, because a `get_messages` replay drops custom entries — so a `wait_task` block keeps naming the command it waits on after a resume, including one whose task already exited in the earlier process, instead of falling back to a bare task id. Ownership is the **session that produced the record**, never the pid: a **fork or clone** (`/fork`, `--fork`) copies the transcript, so it can see the parent's tasks — and will not adopt them. They are listed only by `list_tasks(include_finished: true)` as `running elsewhere (session …)`, and `wait_task` / `stop_task` / `task_input` refuse them, so two sessions can never fight over one process. The same marker appears when **another live pi process on the same session** has adopted the task (pi takes no lock on the session file; the adopting process appends a claim naming its pid). On a clean quit the extension records the ids it killed, so the next run reads them as `stopped (SIGKILL)`; a task that ended while no pi process was watching has an unknown exit status, and the report says so.

**Wake report.** When a task exits with nobody attached, the extension reports completion with a panel ENTRY (immediate, never model context — see the panel row above) plus a report that reaches the agent's context and persists in the transcript. The report is one structured block rather than prose: the first line is `[SYSTEM NOTIFICATION - NOT USER INPUT]` (custom messages arrive as user-role text, and without the banner models read them as human input), the second is a single sentence, and the payload sits in `<system-reminder>` around one `<background-task>` element per task carrying `id`, `status` (`running` / `completed` / `failed` / `stopped` / `unknown` — the last for a task that vanished unobserved, so its exit status is genuinely unknown), `exit_code`, `signal`, `duration_ms` and `output` attributes. A single task's element also holds the command, the exit summary and the last 40 lines **and 4 KiB** of output (capped on both), followed by the output file and a `wait_task` pointer; that tail is escaped as **text**, so a program that prints `</system-reminder>` cannot end the block or forge a second element. A batch keeps one element per task, whose text is the command, and omits the tails, so a burst does not flood the context. Delivery depends on what the agent is doing: **idle** → a turn starts at once, and completions landing in the same burst share that one wake (a short timer merges them, so two tasks exiting together cost one message and one turn instead of one wake per task); **mid-run** → the report is appended at the next turn boundary and the agent is asked to continue, so it reacts in the same run; **aborted run** → the report is kept and read on the next turn, nothing is woken. The text is authored in one place and handed over unchanged, so the fallback that re-injects a lost report delivers exactly what was computed. It is *confirmed* in one of two ways: the exact text is observed in the request about to be sent, or the turn a fallback injection was added to ends with outcome `completed` — an injection lives in a per-request copy that is never persisted, so a request that fails leaves the report `sent` and the next attempt injects it again (the model may therefore see the same report more than once across attempts, which is the price of never losing it).

### From the prompt

The same background path is available to you through [direct bash mode](#direct-bash-mode-): prefix the `!` command with `&` —

```
!& npm run dev
```

— and the command starts in the background instead of streaming into the chat. You get an immediate confirmation with the task id; completion is still reported to you (see below). A bare `&` with nothing after it is rejected with an error.

### The `:PiTasks` panel

`:PiTasks` (`pi.tasks()`) toggles a live panel listing the background tasks of the current tab's session — press `A` to toggle between the current-session view (the default) and every session's tasks (rows from other sessions are dimmed, and prefixed with their tab number when the row knows it, e.g. `#2 ·` — a row folded out of a sub-session's transcript has no tabpage of its own; a tab without a session shows everything). Tasks belong to the session that started them: closing the owning tab kills its background processes and removes its rows. Within the view, running tasks come first (oldest start first), then finished ones newest-last-end first. The panel uses the shared side-panel container (`lua/pi/ui/panel_header.lua`, also used by `:PiTodo` and `:PiCompactions`): a blank spacer, the dimmed title line with the terminal icon and the counts (` Tasks · N running · M finished`) between blank spacers, and every content row carries a 2-space inner padding. An empty registry has nothing to count, so it keeps the bare ` Tasks` title and renders the panel's **empty state** under it — a headline, a dim second line and the `? help · q close` cue, centred on the column width, degrades the same way as `:PiTodo`'s. The wording names the reason: `no tasks in this session` with `A  shows N in other tabs` when only other sessions have tasks, `no session in this tab` without one, and otherwise `no background tasks` with `!& npm run dev  starts one` — the key and the prefix that get the user out of the empty state. This panel's copy is English only, like its rows. Each row is a status dot (`●` blinking while running, steady colors for failed, a dim `◌` for completed/stopped/unknown), a braille spinner on running rows, the (truncated) command, and an `id · duration` subtitle — the dot already carries the status; a live `mm:ss` clock while running, an age (`3m ago`) once finished. The list buffer is shared across tabs (filetype `pi-tasks`) with one window per tab, and the 1-second animation (running rows' clock/spinner, finished rows' relative age) runs only while a window is visible. The panel lives in the **right column** by default (`tasks_panel.position = "right"`, `tasks_panel.width` sizes that column), and shares it with the todo panel instead of opening a second one: the column divides its height by each panel's configured share, with the stacking order sessions → tasks → todo. Set `tasks_panel.auto_open = true` to open the panel automatically when a background task starts in the current tab (default false). Set `tasks_panel.open_with_chat = true` instead to make the panel part of the chat UI: it opens together with the chat — on screen the moment the session opens, and again after `:PiToggleLayout` / `:PiToggleChat` re-show the chat — and it stops closing itself when the last task finishes (the all-tasks-finished auto-close above is disabled while the flag is on, since an always-present column being torn down after the first completed task is not what the user asked for). It shows its empty state until the first task appears. The two flags can be combined. Without `open_with_chat`, the panel also closes itself: once the session's background tasks have all finished, the owning tab's panel closes automatically — it waits for every running task and never closes while you're looking at it.

From the panel (all buffer-local, only inside the tasks list):

| Key | Action |
| --- | --- |
| `<CR>` / `o` | Open this task's output in a vsplit (cursor stays in the list) |
| `a` / `i` | Open the output and focus it |
| `p` | Preview the output live in a float; `p` again closes it |
| `x` | Stop the task under the cursor (confirms, then SIGTERM to its process group; SIGKILL after 5 s if it does not exit) |
| `D` | Delete the task's log file from disk (finished tasks only, confirms; a running task is refused — stop it with `x` first) |
| `R` | Redraw the list |
| `q` | Close the panel |
| `?` | Toggle a help overlay listing these keys |

Output views are read-only (`pi-task-output` filetype, `q` closes) and tail-read large outputs: files over 256 KB are read from the end, capped at 10000 lines. The `p` preview opens a live float for the task under the cursor: a header shows the full command (`$ …`) over a dimmed metadata block — id, status (with exit code/signal once terminal, or `exit status unknown` when nobody watched the exit), pid, a `running for mm:ss` clock that becomes `ran for mm:ss · ended … ago`, and the output path — followed by the output tail (up to 1000 lines). While the task runs the tail is re-read every 500 ms and the view follows the newest line (the cursor sticks to the bottom only when it was already there, or the float is unfocused); a terminal status updates the header one last time and then the preview freezes. Stopping a task sends SIGTERM to the process group recorded for it (the extension spawns each task detached, so its pid is the group id and grandchildren stop too) and **escalates to SIGKILL if the group has not exited 5 seconds later** — the same rule the agent's `stop_task` applies, so a process that traps or ignores SIGTERM cannot leave a row reading `stopped` while it keeps running. The escalation is disarmed the moment the backend's own `stopped` event arrives, so a task the backend already settled is never killed behind its back; the authoritative state still comes from that event, so the row updates even if you stop it elsewhere. The registry itself is in memory only, but the backend is not: when a session starts on tasks an earlier pi process left behind ([see above](#from-the-agent)), the extension re-reports the ones still running, so their rows reappear and `x` works on them — with their real elapsed time, not a clock starting at the adoption.

**Task logs do not pile up.** Every background task writes its stdout and stderr to `tmpdir()/pi-bash-<id>.log`; a foreground command's log is removed on a clean attached exit, but a background task's log is kept, because `wait_task` and the panel row still point at it. It is not kept forever: a background log's default lifetime is **7 days**, overridable with `PI_BG_TASK_LOG_TTL_MS=<ms>` in the backend process's environment (read when the sweep runs). Once per process, at session start and **after** the transcript fold, the extension lists `tmpdir()` and deletes only the names it wrote itself (`pi-bash-<id>.log`) whose mtime is older than that TTL **and** whose task this process knows nothing about — a task that is running, adopted from the transcript, or finished in this session is never touched, since a row and a `wait_task` may still name its path. `D` in the panel is the immediate version: it deletes the log of the task under the cursor after a confirmation, refuses a running task (stop it with `x` first), and the row then reads `… · log removed`, where `o` and `p` say the log was deleted instead of failing to read it.

Whenever a task reaches a terminal state — `completed`, `failed`, `stopped`, or `unknown` (an exit nobody was watching, so the status is genuinely unknowable) — the agent is told, and the panel row updates in place at the same moment — the panel channel is an extension ENTRY (`entry_appended`), which core delivers immediately, unlike a message it would hold until the turn boundary. A check-in is **not** a terminal state: a deadline or lifetime note leaves the row (and the task) running, carries no panel `details`, and a task that outlived its deadline or the lifetime cap still ends with its usual terminal row and its usual exit report, exactly once. Which channel carries that exit depends on what the agent is doing: idle → a turn starts only if `background_tasks.wake_on_completion` allows a paid turn (the default `never` does not, so the report waits for your next message); several tasks finishing in the same window share a single report (the wake is coalesced, on the idle path as well as at the turn boundary), so two completions never cost two turns — but a paid turn is **gated**, because it is priced by the whole conversation: with nobody at the editor, with the prompt cache older than the window, with a task that predates your last message, with a run that already bought its one continuation, with a `failure` policy and no failure in the burst, or with the per-prompt allowance spent, the report is held instead of spent, the row reads `held (<reason>)`, and the report arrives with your next message exactly once (see [the completion-wake gate](extensions.md#the-completion-wake-gate)); mid-run → the report arrives at the next turn boundary — for free when that boundary still has tool results, and through the same gate when the model has just produced its final answer; aborted → the report waits for the next turn instead of starting one. If the agent was itself blocked on that task (`wait_task`, a `stop_task` that waited for it to die, or a foreground call that outlived its window), the output arrives as that tool result instead, so nothing is reported twice. The `wait_task` block in the chat reads the same way as a panel row rather than as a bare id: its body is the task's command followed by the id and the attach window (`npm run dev · b3f2a1 (timeout 30s)`), plus the needle when the call carried one (`npm run dev · b3f2a1 (timeout 30s) · until "listening on"`) — a needle the model merely stringified (`"until": "null"`) counts as absent, see [optional arguments a model stringified](#optional-arguments-a-model-stringified) — and its header carries the outcome — `still running` when the wait hit its own deadline (not a failure; the process keeps running), `exit 1` / `signal SIGTERM` for an abnormal exit, nothing on a clean exit (where the result body already reports `exited with code 0`), `matched` when the needle appeared, and `pattern not seen` when the wait's own deadline closed without it (an exit badges its exit code or signal instead, and the result body says whether the needle was ever printed). A `stop_task` block reads the same way (`npm run dev · b3f2a1 (grace 5s)`) and badges only what needs attention: `killed` when SIGTERM had to be escalated, `still running` when the stop did not take, `stop cancelled`, `already exited`. Panel placement and sizing are configured under [`tasks_panel`](configuration.md); the completion-wake policy under `background_tasks` in the same file; the colors are the [`PiTasksList*`](highlight-groups.md#background-tasks-panel) highlight groups.

### The background-task note in the chat

A report that reaches the agent as a **message** also leaves **one dim line** in the chat history, so you can see what the agent was told without reading its context: `⚑ b3f2a1 · completed (exit 0) · 1.2s`. The channels differ in *when* the line appears. The idle wake, a check-in and the startup summary are messages, so their line lands with them; a report the agent is handed at a **turn boundary** is appended as an entry instead, so its line shows up when the transcript is replayed (a resume, a `:PiTree` switch, a compaction rebuild); and a report carried only by the `context` fallback never becomes a message at all, so it leaves no line — it exists for a single request and is not persisted. It is one line per **reported task** — a coalesced wake naming three tasks leaves three lines, in payload order — and a check-in says so instead of pretending to be a result: `⚑ b3f2a1 · still running (deadline check-in) · 3m12s` or `⚑ b3f2a1 · still running (lifetime cap passed) · 24h00m`. A task whose exit nobody was watching reads `⚑ b3f2a1 · exit status unknown`, with no exit code and no signal, because that absence is exactly what the state means. A long command line is cut at 120 columns with `…`, so a note never pushes the chat into horizontal scrolling.

The line is **UI only**: it is derived from the `pi2_bg_task` message the model already receives, so nothing is added to the context, nothing is sent twice, and there is no second delivery channel to keep in sync — the message is the source, the line is a rendering of it. Because that message is persisted in the transcript, the line also comes back after a **resume** (or a `:PiTree` branch switch, or a compaction rebuild): the replay path re-derives it from the replayed message rather than from a live event — which is also the only path a boundary-delivered report's line exists on.

Task state changes (`started`, `completed`, …) and every other custom extension message still render **nothing** in the chat: a note needs the extension's `[SYSTEM NOTIFICATION` banner and a `<background-task>` element, and a task *starting* is not a report — the panel is where that shows up, fed by extension entries that never enter the model's context. The one exception is the startup orphan summary, which carries the banner and a bracketed `[Background bash tasks …]` line but no element; it renders that summary as a single line. The note is styled by [`PiSystemNote`](highlight-groups.md#chat-history).

## Loops

A **loop** repeats a saved prompt in the current session on an interval — for example "check the test failures and fix one" every 10 minutes — at wall-clock times with a cron expression or `at=HH:MM`, or with `pace=auto` on a dynamic interval chosen by the model within configured bounds. By default (`context=reuse`) the loop submits the prompt as an ordinary user message to the session conversation; with `context=fresh` each round instead runs in its own clean-context `loop_round` child session (see [Context modes](#context-modes)). Loops are local to π² (no extension, no model tool): the plugin only submits the prompt to the session when it is idle, so the session's model, thinking level, tools, extensions, diff review and permission interception all apply unchanged — loops add no bypass and no LLM-facing tool. For an objective that should keep being pursued and evaluated until it is done, see [Goal](#goal).

`/loop` appears in the prompt's `/` completion alongside the backend commands and the other [frontend-local commands](#slash-commands), with source metadata `local`. After `/loop ` on the first line, its arguments also complete in both completion paths — see [Prompt argument completion](#commands) under Commands.

### Commands

Start a loop from the prompt with `/loop <args>` or from the command line with `:PiLoop start`; bare `/loop` (no arguments) or `:PiLoop form` opens the interactive [Loop Builder](#loop-builder-form) form instead. The prompt is optional: an options-only start (`/loop 5m`) or the form's default prompt/`:PiLoop start` uses the resolved default prompt (see [Prompt source](#prompt-source)):

```
/loop 5m
:PiLoop start
/loop 5m run the test suite and fix the first failure
:PiLoop start 5m run the test suite and fix the first failure
/loop pace=auto 5m run the test suite and fix the first failure
/loop 5m until=FINISHED check the test suite and fix one failure
/loop cron="0 9 * * 1-5" tz=Asia/Shanghai check the overnight build
/loop at=09:30 check the inbox
/loop context=fresh 10m continue the task with a clean context
```

The start syntax is `/loop [interval] [cron="..."] [at=HH:MM] [tz=ZONE] [max=N] [for=DURATION] [until=TEXT] [pace=auto|fixed] [context=fresh|reuse] [prompt]` (`:PiLoop start` accepts the same grammar):

| Part | Meaning |
| --- | --- |
| `interval` | Optional time between turns; units `s`, `m`, `h`, `d`, decimals allowed (e.g. `30s`, `1.5h`). Default `loop.default_interval_ms` (10 minutes). Values under one minute are clamped to 60 seconds with a warning. For `pace=auto` this remains the loop's base interval but settled rounds use the marker/fallback rules in [Self-paced loops](#self-paced-loops). Cannot be combined with `cron=`/`at=`. |
| `cron="EXPR"` | Optional strict five-field cron expression (`minute hour day-of-month month day-of-week`), quoted so the fields can contain spaces. See [Cron and at schedules](#cron-and-at-schedules). Cannot be combined with `interval`/a leading duration or `at=`. |
| `at=HH:MM` | Optional daily time in strict two-digit 24-hour form, sugar for the cron expression `M H * * *`. Cannot be combined with `interval`/a leading duration or `cron=`. |
| `tz=ZONE` | Optional IANA time zone for `cron=`/`at=` (e.g. `Asia/Shanghai`, `UTC`). Requires `cron=` or `at=`; without it the loop uses `loop.cron.default_tz` or the local time zone. |
| `max=N` | Optional positive integer cap on iterations (`max=0` is rejected). Default: unlimited. |
| `for=DURATION` | Optional **expiry** from creation (`s`/`m`/`h`/`d`), must be positive; may shorten the default 30-day lifetime, durations over 30 days are rejected. It is not an interval; the API's `duration`/`expires_in_ms` option has the same expiry meaning. |
| `until=TEXT` | Optional completion condition. `TEXT` is a single non-empty token with no whitespace; only that token is consumed, so any following tokens belong to `<prompt>`. `TEXT` is matched as a case-sensitive substring against the visible text of the round's last assistant message (see [Rules and limits](#rules-and-limits)). |
| `pace=auto\|fixed` | Optional pacing mode (default `fixed`). `pace=auto` makes each settled round's trailing HTML marker choose the next delay within `loop.self_paced.min_interval_ms`/`max_interval_ms` (or stop the loop) instead of using the fixed interval; `pace=fixed` keeps ordinary interval scheduling and ignores markers. Cannot be combined with `cron=`/`at=`. See [Self-paced loops](#self-paced-loops). |
| `context=fresh\|reuse` | Optional per-round context mode (default `loop.context`, itself `"reuse"`). `reuse` runs the round in the session conversation as before; `fresh` runs each round in a clean dedicated `loop_round` child session with only this round's prompt and loop metadata — no parent conversation history — under the same cwd, model/thinking, extensions/tools/permissions and diff review. An explicit option overrides `loop.context`. See [Context modes](#context-modes). |
| `<prompt>` | Optional; everything from the first non-option token on (trimmed). When omitted the loop resolves its prompt lazily from the default prompt sources under [Prompt source](#prompt-source) at start and before every round; an explicit prompt is literal and never reads files. It cannot start (first token) with the local control commands `/loop`, `/new`, `/tree`, `/fork` or `/clone` — those would never reach the backend. Other slash commands are sent to the backend as part of the prompt as usual. |

`max=N`, `for=DURATION`, `until=TEXT`, `pace=` and `context=` may come in any order after the optional interval or schedule. Quoting is supported only for `cron=`, `at=`, `tz=`, `pace=` and `context=` (single or double quotes); an unclosed quote is an error, and the prompt remainder after the first non-option token is preserved as written (including its quotes and internal spacing). `cron=`/`at=` are mutually exclusive with an interval or leading duration, with `pace=auto`, and with each other, and `tz=` requires `cron=` or `at=`. Management commands:

| Command | Action |
| --- | --- |
| `/loop list` | List active loops in the current session, including each loop's `context` and round status/id when present. |
| `/loop status [id]` | Show all loops, the one loop when only one exists, or the loop identified by full id or unique id prefix, with context and round fields (`round_session_id`, `round_session_file`, `round_status`) when present. |
| `/loop pause [id]` | Pause a loop (cancels its next scheduled turn; a round already running continues). |
| `/loop resume [id]` | Resume a loop (starts the next round immediately when the session is idle, otherwise after the current round settles). |
| `/loop run [id]` | Run one extra round now without moving the loop's scheduled `next_due_at`; coalesced if the session is busy, and still obeys `max`/expiry. |
| `/loop stop [id]` | Remove a loop; a turn already running is not aborted. |

`id` is optional only when the session has exactly one loop. It accepts the full 8-character id or a unique prefix; a missing or ambiguous id is an error.

Management subcommands are matched only when the first token is exactly `list`, `status`, `pause`, `resume`, `run` or `stop` with the grammar above. `/loop 5m list` is therefore an ordinary loop with interval `5m` and the literal prompt `list`.

**Prompt argument completion.** On the first line of the prompt, `/loop ` arguments are offered by both the blink.cmp source and the built-in `<C-x><C-u>` completefunc, each with a short hint (blink.cmp's `labelDetails.description`; the built-in popup's `menu`/`info`). The built-in popup is manual (press `<C-x><C-u>` after `/loop ` or a partial argument). In blink.cmp, after `/loop ` the menu appears when you type keyword characters of an argument name (e.g. `pa`) or use its manual completion key (e.g. `<C-Space>`); after accepting an option such as `pace=`, keep typing value characters or trigger completion manually to see value candidates. The first token offers interval presets (`1m`, `5m`, `10m`, `15m`, `30m`, `1h`, …; the configured default interval — `10m` under the default config — is marked as the default; a numeric prefix expands to `s`/`m`/`h`/`d` durations), the start-option prefixes `cron=`, `at=`, `tz=`, `max=`, `for=`, `until=`, `pace=` and `context=`, and the management subcommands `list`, `status`, `pause`, `resume`, `run` and `stop`. Values complete where a fixed set exists: `pace=` offers `auto`/`fixed`; `at=` offers `HH:MM` presets; `cron=` offers common five-field expressions (quoted automatically, or filling the inner expression and closing the quote when an open quote is already present); `tz=` offers common IANA zones including `UTC`, the configured default zone and `local` (the system local time zone); `max=` offers number presets; `for=` and an initial interval offer duration presets / numeric unit expansion; `context=` offers `fresh`/`reuse`, with the default read from `loop.context` (`reuse` under the default config) and marked as the default in the candidate description (`fresh` runs each round in a clean `loop_round` child session, `reuse` reuses the current session); `until=` offers no value list because its text is a free token. After `status`, `pause`, `resume`, `run` or `stop`, candidates are the current session's active loop ids with a status/schedule/prompt summary; `list` offers no further argument candidates.

Candidates follow what you have already typed: an already-used option is not offered again, and incompatible combinations are filtered out. For example, giving an interval duration suppresses `cron=`, `at=` and `tz=`; choosing `cron=` or `at=` suppresses the other schedule form and interval durations; and once `cron=`/`at=` or `tz=` is present, `pace=` offers only `fixed`. A leading `tz=` still lets `cron=`/`at=` complete afterwards, while interval durations stay hidden. `context=` is independent of these schedule conflicts. Options only exist before the prompt text: once the first non-option/non-duration token starts the prompt, `/loop` argument completion stops, while `@mention` completion inside the prompt is unaffected. Completing the `/loop` command name itself is unchanged.

`:PiLoop` with no arguments toggles the compact [Loops panel](#the-loops-panel), `:PiLoop console` opens the [Loop Console](#the-loop-console) task center, and `:PiLoop form` opens the interactive [Loop Builder](#loop-builder-form); `:PiLoop start <args>` uses the same start grammar as above and starts a loop with a literal prompt or, when the prompt is omitted (`:PiLoop start`, `:PiLoop start 5m`), the resolved default prompt; because the subcommand is explicit, `:PiLoop start` is also the way to start a loop whose prompt begins with a reserved word such as `list`, `pause` or `stop`. The other forms mirror the slash commands: `:PiLoop list`, `:PiLoop status [id]`, `:PiLoop pause [id]`, `:PiLoop resume [id]`, `:PiLoop run [id]` and `:PiLoop stop [id]`. Unknown arguments notify an error.

A bare `/loop` opens the Loop Builder form without submitting or starting anything; an options-only `/loop <args>` (for example `/loop 5m max=3`) or `:PiLoop start` starts a loop using the resolved default prompt below.

### Loop Builder form

Bare `/loop` in the prompt (no arguments), `:PiLoop form`, and `n` in the [Loops panel](#the-loops-panel) all open the **Loop Builder**: a single-screen floating form (title `Loop Builder`, filetype `pi-loop-form`) that collects the same start options as the CLI grammar and starts the loop through the same `pi.loop.start` path. A bare `/loop` only clears the prompt (attachments and pending state are left untouched) and never submits a message or starts a loop by itself. One form is open per tab: opening it again focuses the existing form, and with no active session π² warns `No active session`.

Fields, top to bottom:

- **Schedule** — `interval` (repeat every duration), `cron` (five-field expression) or `at` (daily `HH:MM`). The choice controls which of **Interval**, **Cron** and **At** is shown; **Time zone** appears for `cron`/`at` only.
- **Pace** — `fixed` or `auto` (self-paced, interval only); choosing `cron`/`at` settles pace back to `fixed`.
- **Context** — `reuse` (this conversation) or `fresh` (clean `loop_round` child session per round).
- **Max rounds** (`max=`), **Expires in** (`for=`), **Until marker** (`until=`) and **Prompt** (multiline; empty resolves the [Prompt source](#prompt-source), i.e. project/user `loop.md` then the builtin default).
- **Start loop** — the action row at the bottom.

Values start from the same defaults as the CLI (interval from `loop.default_interval_ms`, context from `loop.context`, pace `fixed`, unlimited max, 30-day expiry, default prompt). Empty values show a placeholder naming the default the backend will use. While editing, the selected field's hint/example, any validation error, warnings and a one-line summary of what will start are shown below the rows; validation uses the same option validator as `/loop` and `:PiLoop start`, so invalid combinations are visible before submitting. Submitting an invalid form stays open and reports the error; a successful submit closes the form.

| Key | Action |
| --- | --- |
| `j` / `k` | Move to the next / previous visible field (or the **Start loop** row) |
| `<CR>` | Edit the selected text field, open the select dialog for a choice field, or submit when **Start loop** is selected |
| `s` | Submit the form and start the loop |
| `q`, `<Esc>` | Cancel: close the form with no loop and no side effects |

The form is normal-mode only (buffer-local keys on the `pi-loop-form` buffer; it is read-only and refuses insert mode). Cancelling restores insert mode if you were typing when it opened; submitting starts the loop through `pi.loop.start` (raising the usual start notifications) and closes the form.

### Cron and at schedules

`cron="EXPR"` uses a strict five-field cron expression: `minute hour day-of-month month day-of-week`. Each field accepts `*`, comma-separated lists (`1,15`), ranges (`1-5`) and steps (`*/5`, `0-30/10`); values are minute `0-59`, hour `0-23`, day-of-month `1-31`, month `1-12` and weekday `0-7` with both `0` and `7` meaning Sunday. When both day-of-month and day-of-week are restricted (neither is `*`), a date matches if **either** field matches (the standard Vixie cron OR rule). Names (`JAN`, `MON`), `L`, `W`, `?` and six-field/second-precision expressions are rejected, as are malformed ranges, steps and out-of-range values; an expression that can never match (for example `0 0 31 2 *`) errors when the next occurrence is computed.

`at=HH:MM` is sugar for a daily schedule: a strict two-digit 24-hour `HH:MM` time is normalized to `M H * * *`. `at=` and `cron=` are mutually exclusive. `tz=ZONE` selects an IANA time zone (for example `Asia/Shanghai`, `America/New_York` or `UTC`); when omitted the loop uses `loop.cron.default_tz`, and when that is `nil` the local time zone. `tz=` requires `cron=` or `at=`. `cron=` and `at=` cannot be combined with an interval or leading duration (nor with each other); `max=`, `for=` and `until=` work with every schedule kind. Remember that `for=DURATION` (and the API's `duration`/`expires_in_ms`) is an **expiry**, not an interval.

Quoting works for `cron=`, `at=`, `tz=`, `pace=` and `context=` (single or double quotes), e.g. `/loop cron="0 9 * * 1-5" tz="Asia/Shanghai" check the build`; `max=`, `for=` and `until=` keep their single-token syntax, an unclosed quote is an error, and the prompt remainder after the first non-option token is preserved verbatim.

A cron/at loop never runs immediately: at start, after each settled round, and on resume the next occurrence is computed strictly after the current wall-clock time (a time matching the current minute is skipped for the next one). Resume waits for that next occurrence instead of starting at once (unlike an interval loop). While the session is busy, missed occurrences coalesce into at most one round when it becomes idle — there is no per-occurrence catch-up. `run_now` runs one extra round without moving the scheduled next occurrence, is coalesced while busy, and still obeys `max=`, expiry and `until=`.

DST transitions follow the chosen zone's wall clock: a spring-forward local time that does not exist is skipped and the loop waits for the next valid matching occurrence; a fall-back repeated local time fires once, at the earlier UTC instant. `loop.cron.jitter_ms` (default `0`, off) adds a random delay of up to that many milliseconds to cron occurrences.

The default 30-day expiry still applies to cron/at loops and can expire before a far-off next occurrence (for example a yearly date or `0 0 29 2 *`); `for=` can only shorten it. The persisted per-session record stores the schedule fields (`cron`, optional `tz` and the next wall time) with the usual loop state, so a restored cron loop keeps its schedule and occurrences missed while Neovim was closed are not replayed.

### Self-paced loops

With `pace=auto` (set on `/loop pace=auto …`, `:PiLoop start pace=auto …`, or `pi.loop_start({ pace = "auto", … })`), an interval loop becomes **self-paced**: after each settled round, the model can choose the next delay — or finish the loop — by ending its final visible assistant message with an HTML comment marker:

```
<!-- pi-loop next=3m reason="waiting for CI" -->
<!-- pi-loop next=stop -->
<!-- pi-loop next=done -->
```

- **Marker contract.** `next=` takes a duration using `s`, `m`, `h` or `d` units (decimals allowed, same syntax as `interval`/`for=`) or `stop`/`done` (equivalent: finish this loop). The marker must be the **last content** of the final assistant message, must be the **only** marker in that message, and is a single HTML comment. `reason` is optional, single-line, must not contain `-->`, and is truncated to 200 bytes.
- **What is parsed.** Only the final assistant **visible text** of a loop-triggered round that neither errored nor was aborted is parsed: markers in thinking blocks, tool calls or tool output, and user text are ignored. The model can only choose the current loop's next delay or stop that loop — it cannot create, modify or list loops, change the prompt, or bypass the local control-command restrictions; `/loop` and `:PiLoop` management commands are unchanged.
- **Fallback and clamping.** A missing, malformed, duplicate or non-trailing/not-at-end marker is not an error: the loop falls back to its configured base interval (`interval_ms`, which defaults to `loop.default_interval_ms` when no interval was given), clamped to `[loop.self_paced.min_interval_ms, loop.self_paced.max_interval_ms]` (defaults 60 s to 1 h), records `last_delay_source = "fallback"` and warns once for that state entry (deduplicated, not on every round). A syntactically valid marker duration outside the bounds is clamped to the nearest bound, records `last_delay_source = "clamp"` and warns. A valid in-range duration records `last_delay_source = "marker"`. Fallback happens on any round without a valid marker, never pausing the loop.
- **Scheduling.** The next round is due at `agent_settled` + delay; the first round still runs immediately. Settlement precedence is: abort/error handling first (an aborted round pauses the loop; error rounds count toward failures and do not parse markers), then `until=TEXT`, then `max=N`/expiry, then `next=stop`/`done`, then the marker delay. If `until` and `next=stop`/`done` both match, the loop is removed with the notice from the first matching condition.
- **Extra rounds.** An extra round from `/loop run` does not move the scheduled `next_due_at`; it still responds to `next=stop`/`done` and records `last_delay_*` with `last_delay_source = "extra"` for observability.
- **Configuration bounds.** `loop.self_paced.min_interval_ms` (default `60000`) and `loop.self_paced.max_interval_ms` (default `3600000`) are read from live configuration at settle time; invalid bounds such as `min_interval_ms > max_interval_ms` fall back to the defaults.
- **Rendering and transcript.** To tell the model the contract, a fixed static instruction suffix is appended to the outgoing prompt of a self-paced loop (after `@mention` expansion); `loop.prompt`, the user-message label, preview and statusline keep the original prompt. The trailing marker (and that suffix on replay) is hidden from streaming history, copy sources (`gy`/`:PiCopy`) and history replay; the session's JSONL file still contains the raw suffix and marker. Ordinary non-loop turns keep their HTML comments untouched.
- **Persistence.** Saved loop records keep `pace`/`self_paced`, the base `interval_ms`, and `last_delay_ms`/`last_delay_reason`/`last_paced_at`/`last_delay_source`, so self-paced state survives a restore; the instruction suffix is regenerated rather than stored in the loop record. `pace=auto` conflicts with `cron=`/`at=` (`tz=` then has no meaning), while `pace=fixed` (the default) leaves interval loops exactly as before.

### Prompt source

When a start omits `<prompt>`, the loop resolves its prompt lazily from the first available source in this order:

1. **Project:** `<cwd>/.pi/loop.md` — the session's working directory; a [worktree session](worktrees.md) uses its worktree path.
2. **User:** `<agent_dir>/loop.md` — `<agent_dir>` is the config `agent_dir` when set, else `PI_CODING_AGENT_DIR`, else `~/.pi/agent` (see [Configuration](configuration.md)).
3. **Builtin:** `Continue the current task. Check for remaining work and make progress; if the task is complete, report that clearly.`

Resolution happens at start and again before every round, so edits to `loop.md` take effect on the next round and deleting a file falls back to the next source. An explicit prompt in the command is literal: it never reads prompt files (`prompt_source = "literal"`).

Prompt files are read as plain text with no template substitution, regular files only, and a bounded read: content is truncated UTF-8-safely at 25,000 bytes (the snapshot records `prompt_truncated`). Symbolic links at the project path are rejected; symbolic links at the user path are allowed. Read/validation problems are warned at most once (warn-once) and resolution falls back to the next source. π² never creates or rewrites `loop.md`. Each loop snapshot records the resolved `prompt_source` (`literal`, `project`, `user` or `builtin`), the optional `prompt_path` when a file was read, and optional `prompt_truncated` when the 25,000-byte cap applied.

### Context modes

Every loop has a `context` mode: `reuse` (the default, from `loop.context`) or `fresh`, selectable per loop with `context=fresh|reuse` in `/loop` / `:PiLoop start` or `pi.loop_start({ context = ... })` (an explicit argument overrides `loop.context`). Snapshots always carry `context` (`"reuse"` | `"fresh"`).

- **`reuse`** keeps the original behaviour: each round submits the loop prompt as an ordinary user message in the loop's parent session conversation, so the model sees the whole session history.
- **`fresh`** gives every round a clean context. When a round actually fires, the plugin creates a dedicated `loop_round` child session on demand — nothing is pre-created and `setup()` pays zero cost for loops that never run. The round's initial input contains only that round's prompt plus loop metadata (`loop id`, iteration, max, until, workspace); the rest of the state carries over through files and git, not through parent conversation history. The round runs in the same cwd as the parent (a worktree session uses its worktree checkout; a borrowed worktree is not created, pushed or merged). It inherits the parent's pinned model and thinking level, and the parent-style extensions, tools, permissions and diff review. Rounds are serial and single-flight: at most one round of a loop runs at a time.
- **Parent chat stays clean.** In `fresh` mode the parent chat only gains UI-only trigger/settlement notices for each round — they never trigger a model turn in the parent session (the chat shows in-place task cards instead, see [Task cards in the chat](#task-cards-in-the-chat)). The parent session is still named: when the loop starts (or is restored and the session is unnamed), π² hands the resolved loop prompt to the bundled [auto session titles](sessions.md#auto-session-titles) service through a private RPC trigger the extension consumes without creating a message or a run. The extension first writes a deterministic fallback title (`Loop: <cleaned prompt>`, clamped to `title.max_width`), so the parent is never left `(unnamed)` even with `title.enabled = false` or a failing model; AI generation (when enabled) refines it, and your own rename always wins. In `:PiSessions` each loop is one grouped row under its parent (live progress, `R<n>[/<m>]` and the latest round's headline), not per-round child rows; a round transcript opens in the read-only viewer (see [Sessions → Fresh loop rounds](sessions.md#fresh-loop-rounds)). Agent tools (`list_subagents`, `read_subagent`, `dispatch_subagents`, `message_subagent`) do not treat loop rounds as sub-agents, and rounds do not occupy `subagent.max_children`.
- **Completion.** A fresh round's final assistant text drives `until=TEXT` exactly like a reuse round. After the round settles its RPC is closed (deferred while the round session is being viewed); `loop.keep_rounds` (default `5`) bounds only the fresh-round **manifest rows** under the session tree per loop, while every round's session JSONL file stays on disk. It never trims the ledger, the chat task cards, the Loop Console history or the read-only round access: a round whose manifest row was trimmed still opens read-only from its recorded ledger descriptor.
- **Control and lifecycle.** `pause` and `stop` do not abort a round already running; a parent `/abort` cascades and aborts the active round. Replacing the parent conversation (`/new`, fork, clone, or resuming another conversation into the tab) clears the loop and interrupts/cleans up active rounds. The loop lifecycle is anchored to the parent session: closing a round child session does not affect the parent loop. Persistence saves `context` and the recent round references; on restore a round left `running` is marked `interrupted`.

### Rules and limits

- **At most 50 active loops per session.** Starting one past the cap is rejected.
- **One loop-triggered turn at a time per session.** Serial execution; when several loops are due they are coalesced (no catch-up runs) and run in order of `next_due_at`, then creation order. A loop only starts when the session is idle and its RPC is alive — not while streaming, compacting, retrying or detached-busy.
- **First turn starts immediately** for interval loops when the session is idle; cron/at loops wait for their next wall-clock occurrence (see [Cron and at schedules](#cron-and-at-schedules)). Each later interval turn is due `interval` after that loop's previous `agent_settled` time (or the marker/fallback delay for `pace=auto`, see [Self-paced loops](#self-paced-loops)); cron/at loops schedule the next matching occurrence after settling.
- **Abort pauses the loop.** An aborted loop turn pauses that loop (reason `aborted`); it continues only after `resume`.
- **Errors pause after consecutive failures.** A failed loop turn increments that loop's `consecutive_failures`; the loop pauses at `loop.max_consecutive_failures` (default 3). Any successful turn resets the count to 0.
- **Expiry and max iterations.** A loop expires 30 days after creation by default (or sooner with `for=`); reaching expiry or `max=N` removes the loop with a notice. For a cron/at loop the default expiry still applies and may arrive before a far next occurrence, so the loop can expire without running again.
- **Completion condition.** With `until=TEXT`, each round that settles without error and was not aborted is checked: if the visible text of the round's last assistant message contains `TEXT` (case-sensitive substring), the loop is removed with the notice `Loop <id> finished (completion condition met)`. Error and aborted rounds do not trigger it, and extra rounds from `/loop run` are checked the same way.
- **No token or cost budget.** Loops do not meter tokens or cost; pause or stop them yourself.
- **Deferred while a goal is active.** While the current session has an [active goal](#goal), the frontend defers timed loop rounds; loops resume once the goal pauses, finishes or is cleared.
- **Persistent by default.** Loops are saved per session under `loop.persist_dir` (default `stdpath("data")/pi/loops`) and restored when that session is reopened, including after a Neovim restart: closing the session/tab, stopping its RPC process (`:PiStop`) or quitting preserves them. Saved records keep `context` and the recent fresh-round references (including `round_session_id`/`round_session_file`/`round_status`), and cron/at records keep their schedule fields (`cron`, optional `tz` and next wall time) with missed occurrences while closed not replayed; self-paced records keep `pace`/`self_paced`, their base interval, and `last_delay_ms`/`last_delay_reason`/`last_paced_at`/`last_delay_source`. Restoring revalidates every record — paused loops stay paused, a saved running loop returns waiting, a saved `running` round is marked `interrupted`, an overdue interval loop runs at most one catch-up round once the session is idle, future due times keep their remaining delay, and expired or `max=N`-reached loops are dropped. A restored loop still submits through the normal prompt path and obeys the same permissions and limits. Restoring does not auto-open the Loops panel; a notification reports the restored count (invalid or over-limit entries are dropped with a warning). Per-session files untouched for 30 days are pruned by a deferred, bounded sweep; `setup()` never reads or scans the loop directory. Stopping a loop saves the remaining list (stopping the last one deletes the saved record), and replacing the current conversation (`/new`, `:PiFork`, `:PiClone`, a `:PiTree` branch switch, or resuming another session into the tab) discards the current conversation's saved loops; resuming a session restores that session's own record. `loop.persist = false` disables all loop disk persistence (no reads or writes). Hiding the chat/UI (`:PiToggleChat`, closing the Loops panel) keeps them running.
- **Corrupt records are isolated.** A damaged or unknown-version loop file warns once and is quarantined next to the original as `<key>.json.corrupt`, never crashing or blocking other sessions; invalid entries are dropped and the rest restored.
- **No new permission model.** Each loop turn is a normal prompt submission through the session's chat path; it inherits the session's model/thinking/tools and any installed diff-review/permission extension. No LLM tool is registered; the model cannot create, list or manage loops.

A `reuse` loop's submissions still render as ordinary user messages carrying a loop tag (`  ↻ loop <id> · #<iteration>`, using `labels.loop_message`) highlighted as `PiLoopMessageLabel`; `fresh` loop rounds render as [task cards](#task-cards-in-the-chat) plus the round rows in the Loop Console.

### Statusline

The prompt statusline's `loop` component summarises the current session's **active** loops (closed
loops never contribute) and is hidden when there are none. With a running fresh-context round it
shows that task instead of a count:

- running round: `⏵ <task title> · R<n>[/<m>] · <round status> [mm:ss]` (the title and elapsed
  time are omitted when unknown), `⏸` when the round is paused;
- one waiting loop: `↻ 1 active · waiting · next mm:ss` (the countdown only when a due time is
  known);
- otherwise a count breakdown: `↻ <N> active` followed by ` · <n> running`, ` · <n> waiting` and
  ` · <n> paused` for the states that exist;
- all loops paused: `⏸ <N> paused`.

Colours follow the round outcome (`PiLoopRoundRunning` / `PiLoopRoundSuccess` /
`PiLoopRoundFailed` / `PiLoopRoundAborted` / `PiLoopRoundInterrupted`), a paused state
`PiLoopCardWarn` and a waiting/compact summary `PiLoopCardMeta`; the count glyph comes from
`labels.loop_message` (default `↻`). The default layout is `context`, `attention`, `queue`,
`goal`, `loop`, `compaction` on the left; configure it under `statusline.layout` (see
[Configuration](configuration.md#statusline)).

### Read-only rounds and history

Fresh loop rounds are also recorded in a per-session **ledger** (an append-only journal under
`stdpath("data")/pi/loops_history`, one file per session, written only while `loop.persist` is on),
which is what the chat task cards, the Loop Console, `:PiSessions` loop rows and
`pi.loop_rounds` / `pi.loop_history` read. The ledger is honest about its bounds rather than
inventing data:

- Reads fold the last 4 MiB of the file and cap the result at 200 rounds per loop and 500 events
  per session; anything dropped is reported (`rounds_dropped`, `events_dropped`, `truncated`), and
  the Loop Console prints `history truncated · N round(s), M event(s) dropped`. Older rounds are
  **not** backfilled from manifests or transcripts and there is no cross-restart recovery of a
  round that the ledger never recorded.
- A ledger round still marked `running` **without a live owner** — the editor closed mid-round, the
  loop was stopped, or the snapshot is history-only — is projected as `interrupted` (`stale`), never
  as `running`. Only a live snapshot's active round can render as running.
- Opening a round (Loop Console `o` / `<CR>` on a round row, the Loops panel's `o`, `pi.loop_history`
  descriptors) uses the read-only sub-session viewer: it never revives, spawns or rebinds a session,
  and `<CR>` inside that viewer only notifies. A round whose manifest row was trimmed by
  `loop.keep_rounds` still opens because the ledger keeps its transcript descriptor.
- **Paging between rounds.** The viewer is handed the loop's whole round list, so `[r` and `]r` walk
  to the **older** / **newer** round in place — the same float, buffer and keymaps, only the
  transcript is replaced; there is no wrap-around, and a boundary press just says you reached the
  oldest/newest round. The float title names the neighbours on its two edges (`‹ R1` on the left =
  older, `R3 ›` on the right = newer) and shows a dim placeholder at either end, so the round you
  are reading is always framed by the ones you can page to. Fewer than two rounds registers no
  paging keys and keeps the plain title. Like the rest of the read-only round surface this is
  fresh-context only: a `reuse` loop's rounds live in the session conversation.
- Reuse-context rounds run inside the session conversation, so they have no ledger record — the
  read-only round surfaces are for fresh-context loops, and `:PiSessions` shows one grouped loop row
  per loop (with live progress while running) instead of flattening each `loop_round` child.

### The Loops panel

`:PiLoop` (no arguments) or `pi.loops()` toggles the compact **Loops** panel: a live list of the
current tab session's **live** loops (running, waiting, paused — closed loops stay in the Loop
Console) in the shared `pi://loops` buffer (filetype `pi-loops`), with one window per tab. The
panel uses the shared side-panel header (`Loops · N active` or `N paused`; `active` counts running
and waiting loops). When the tab has no session it shows `no session in this tab` with
`open one from :PiSessions`; with no live loops it shows `no active loops` with
`start one with /loop or n` and the `? help · q close` hint. Each row is a status dot (with a
braille spinner while running), the phase word plus elapsed/countdown/paused/closed reason and a
failure count, the task title, `R<n>` or `R<n>/<m>`, and the latest round's error or headline
summary — never a loop id, prompt or metadata dump. The row degrades with width: the result snippet
goes first, then the title shortens, and only when no meaningful title fits (e.g. 16 columns) does
it collapse to the status-dot + phase/countdown line; no row ever overflows the window.

| Key | Action |
| --- | --- |
| `<CR>` | Open the Loop Console on the loop under the cursor |
| `o` | Open the loop's current/latest round in the read-only sub-session viewer (`[r` / `]r` then page to its older/newer rounds) |
| `a`, `i` | Close the panel, return to chat and type at the prompt's end |
| `<Space>`, `p` | Pause / resume the loop under the cursor |
| `e` | Run the loop under the cursor once now |
| `n` | New loop (interactive form) |
| `x` | Stop the loop under the cursor (confirms first; the current round continues) |
| `R` | Refresh the list |
| `q` | Close the panel |
| `?` | Toggle the help overlay |

The `?` overlay lists exactly:

```
<CR>     Open the Loop Console on the selected loop
o        Open the selected loop's current/latest round (read-only)
a, i     Return to chat and type at the prompt's end
p, <Space>  Pause / resume the loop under the cursor
e        Run the loop under the cursor once now
n        New loop (interactive form)
x        Stop the loop under the cursor (current round continues)
R        Refresh the list
q        Close the list
?        Toggle this help
```

Keys are buffer-local to the `pi-loops` buffer. The panel lives in the **right column** by default
(`loop.panel.position = "right"`, `loop.panel.width = 0.2`, `loop.panel.height = 0.35`,
`loop.panel.order = 1`). `loop.panel.auto_open` (default `true`) opens it when the current tab's
current session gets a loop and the panel is not open; an auto-opened panel closes itself when the
last loop is removed unless you are focused on it (deferred until focus leaves).
`loop.panel.open_with_chat` (default `false`) opens it together with the chat; the default
`auto_open` still opens it when a loop appears. Loops restored for a reopened session appear in the
panel when opened but do not auto-open it.

### The Loop Console

`:PiLoop console` toggles the **Loop Console** task center — the detail surface for loops, opened
lazily so nothing on the setup path pays for it. It is a centered float (filetype
`pi-loop-console`) rendering the session's full projection: live loops first, then closed loops
recorded in the ledger, grouped under `Running`, `Waiting · Paused` and `Closed`. Each task is one
line containing only its title (plus a leading `▸` selection marker). At 120 columns or wider the
task list and the selected task's detail share the buffer side by side; narrower layouts drill
down (`<CR>` opens the detail, `q`/`<Esc>`/`<BS>` returns to the list). The header names the
session and the selected task's workspace: the latest round's workspace wins, then the loop's
launch workspace, then the session cwd (the session cwd alone for an empty state); ledger
truncation is reported when present. A session with no loops reads `No loops in this session` with
a hint to press `n` or run `:PiLoop form`.

The detail pane is the single status surface: full task title, `phase`, `R<n>[/<m>]`, `context`,
the close reason when closed, elapsed or next-due timing, the schedule (`cron <expr>` + `tz`, or
`every <duration>`, `max`, `until`, `pace auto`), the prompt wrapped to at most 6 lines (`… +N
line(s)`), the ledger rounds newest-first (capped at 12, `… +N older round(s)`, plus `N round(s)
dropped by the ledger cap`), the selected round's `headline`/`error`/`usage`, and the last three
lifecycle events under `activity`. Moving the cursor selects a task and — inside the detail — a
round; group headings are skipped so one `j`/`k` moves between tasks. The selection bar
(`PiLoopConsoleSelected`) stays in the left list column, never tinting the detail pane, and
`o`/`<CR>` open the selected round read-only.

| Key | Action |
| --- | --- |
| `q`, `<Esc>` | Close the console; in narrow detail view return to the task list |
| `<BS>` | In narrow detail view, return to the task list |
| `<CR>` | Narrow list: open the selected task detail; detail pane / round row: open the selected round read-only |
| `o` | Open the selected round (current/latest when none is selected) read-only |
| `p` | Pause / resume the selected loop |
| `e` | Run the selected loop once now |
| `x` | Stop the selected loop (confirms; the current round continues) |
| `n` | New loop (interactive Loop Builder form) |
| `R` | Refresh from the current projection |
| `?`, `g?` | Toggle the help overlay |

All keys are buffer-local on the `pi-loop-console` buffer and normal mode only. Everything is
read-only apart from those explicit controls: opening a round only replays its recorded transcript,
and the console never spawns, revives or rebinds a session.

### Task cards in the chat

A fresh loop renders as an **in-place task card** in the chat history instead of one line per
lifecycle event: the first event appends the card, later events replace its anchored rows in place,
and closed loops update their existing card with the close reason. The card header reads
`● <title> · <phase> · R<n>[/<m>]` (the glyph changes for waiting `○`, paused `⏸`, failed `✗`,
closed `■` and unknown `◌`), the result row names the latest round's outcome, duration and a
bounded summary (`✓`, `✗`, `⚠` or `↻`), and a footer hints `<CR> expand` / `collapse` plus
`ledger truncated` when the ledger cap dropped data. While the active round is running the header
already shows `running <elapsed>`, so no duplicate `↻ running …` result row is rendered; expanded,
a result round already in the round list is not repeated standalone. `<CR>` on any row toggles the card in place;
expanded it lists one row per ledger round (newest first, capped at 20). Long summaries wrap within
the history width with a two-space continuation indent. `gL` on a card opens the Loop Console at
that loop. See [Highlight groups → Loop task views](highlight-groups.md#loop-task-views).

## Goal

A **goal** is a single session-level objective that keeps being pursued until it is genuinely done. `/goal <objective> [--done <text>] [--turns N] [--tokens N] [--cost X] [--time <dur>] [--verify <cmd>]` sets it and starts the first goal turn immediately; an **independent evaluator model** (no tools) judges every goal-driven turn's evidence, an optional `--verify` shell command is the final completion gate, and guardrails pause the goal on no progress, evaluator failures, budget exhaustion (turns, tokens, cost or active time), abort/error, or a branch switch. The complete guide is [Goal](goal.md).

| Command | Action |
| --- | --- |
| `/goal <objective> [--done <text>] [--turns N] [--tokens N] [--cost X] [--time <dur>] [--verify <cmd>]` | Set the session goal (asks before replacing an existing one) and start the first goal turn. `--turns` defaults to `goal.default_turns` (100); any non-negative integer within the JavaScript safe-integer range is accepted and `--turns 0` means no budget. `--tokens`/`--cost`/`--time` add token, USD and active-wall-clock budgets (`0`/absent = unlimited); `--done`/`--verify` are optional; without `--done`, the objective is the acceptance bar. The objective is at most 20000 characters after trimming and may be multiline — newlines and indentation are preserved verbatim; only the six documented flags are parsed, so any other `--...` text belongs to the objective (a standalone `--` ends flag parsing). |
| `/goal` | Open/focus the [Goal panel](ui.md#goal-pigoal) and show the current status. |
| `/goal edit` | Open the read-only Goal form (Objective / Done when / Turns / Tokens / Cost / Time / Verify). `j` / `k` moves between rows, `<CR>` edits the selected field or submits on **Save goal**, `s` saves, `q` / `<Esc>` cancels, and a rejected submit stays open on the offending field. |
| `/goal pause` / `resume` / `clear` | Pause, resume or clear the goal. |
| `/goal history` | Open the [Goal panel](ui.md#goal-pigoal) showing the recent evaluator verdicts. |
| `/goal status` | Show the current goal status. |
| `:PiGoal` | Toggle the [Goal panel](ui.md#goal-pigoal). |
| `:PiGoal pause` / `resume` / `clear` | Mirror the slash subcommands (sent to the goal extension). |
| `:PiGoal edit` / `history` / `status` | Open the Goal form / open the panel on history / open the panel on status. |

### Goal form

`/goal edit`, `:PiGoal edit`, and `e` in the Goal panel open the **Goal form**: a read-only,
single-screen modal float (title `Edit goal`, filetype `pi-goal-form`) that edits the current goal's
definition. It needs an existing goal (otherwise it warns
`No goal to edit; start one with /goal <objective> ...`). One form is open per tab: opening it
again focuses the existing form.

Fields, top to bottom: **Objective** (required, multiline), **Done when** (optional), **Turns**
(non-negative integer; empty falls back to `goal.default_turns` and shows the placeholder
`(default N)`), **Verify** (optional shell command), and **Save goal** — the action row at the
bottom. Newlines in Objective are shown flattened on its row but preserved when saved. Below the
rows the form shows the selected row's hint/example, an `Error: <message>` line when the current
values are invalid or a submit failed, and the key hint line
`j/k move · <CR> edit · s save · q cancel`. Validation runs live while editing for the two local
rules (empty objective -> `objective is required`; turns must be a non-negative integer; the
extension's own limits apply when the update is sent); a rejected submit keeps the form open,
selects the offending field and shows the error line.

| Key | Action |
| --- | --- |
| `j` / `k` | Move down / up between the rows, without wrapping |
| `<CR>` | Edit the selected field in an input dialog (multiline for Objective), or submit when **Save goal** is selected |
| `s` | Submit the form |
| `q`, `<Esc>` | Cancel: close the form with no change to the goal |

The form is normal-mode only (buffer-local keys on the `pi-goal-form` buffer; it is read-only and
refuses insert mode). Cancelling restores insert mode if you were typing when it opened. Submitting
sends the same `/goal __update <base64url(json)>` payload and preserves the goal's id, state,
counters, history and evaluator usage; a successful submit closes the float and a failed send
keeps it open with the error line.

Goal lifecycle and rules in brief:

- **One goal per session**, persisted branch-aware as session custom entries (`pi2_goal_state` / `pi2_goal_digest`, not in LLM context). Fork/clone/`/tree` inherit the branch's goal; reopening a session or switching branches turns an `active` goal into `paused(recovered)` until `/goal resume`.
- **Turn counting** — `turns_used` counts only goal-initiated turns (the initial `/goal` turn plus automatic continuations). User interjections do not count, do not trigger evaluation, and an active goal continues after the session settles. A positive `max_turns` reaching its limit pauses with `budget_exhausted`; edit `turns` and resume. `max_turns = 0` is unlimited.
- **Independent evaluator** — after each settled goal turn, an independent model (session model by default, or `goal.evaluator.model` as `provider/modelId`, thinking `goal.evaluator.thinking_level` default `low`; an unavailable configured model falls back to the session model with a warning) receives the goal brief, the turn's assistant text plus a tool summary (bounded by `goal.evaluator_max_chars`, default 20000) and recent verdicts, and returns JSON `{ verdict: done|continue|blocked, reason, evidence[], progress, next_step }`. `done` requires evidence. Each attempt has a deadline of `goal.evaluator_timeout_ms` (default 120000) and is aborted on expiry; a timeout counts as a failed evaluation. Its usage is recorded through `pi.appendUsage` as kind `goal-evaluator` and in the goal's `evaluator_usage`.
- **Verify gate** — when the evaluator says `done` and `verify` is set, the harness runs `sh -c <verify>` in the session cwd with `goal.verify_timeout_ms` (default 120000). `goal.verify_max_output_bytes` (default 8192) bounds the tail kept for feedback — it is not a kill threshold, so a green command that prints a lot is not turned into a failure. Exit 0 → `achieved`; non-zero/timeout → treated as `continue` with that tail attached as evidence (the next goal turn's prompt carries its first 300 characters). Both verdicts are recorded (`source` = `evaluator` / `verify`) and the failed verification counts towards `no_progress_limit` instead of resetting the streak. A configured verify command has the final say; `blocked` does not run it.
- **Guardrails** — `goal.no_progress_limit` (default 3; `0` disables) consecutive `continue` verdicts with `progress = false` → `paused(no_progress)`; failed evaluations retry once and two consecutive turn failures → `paused(evaluator_error)`; goal turn error/abort → `paused(error)` / `paused(aborted)`; resume resets the no-progress streak and evaluator failures. `achieved` is terminal; `blocked` is resumable.
- **Visibility** — goal turns are persisted custom messages (`pi2_goal_turn`) shown in history with the UI-only tag `◎ Goal · turn <n>/<max>` (`◎ Goal · turn <n>` without a budget; `labels.goal_message`, default `◎`), rendered as a caption with one blank line above and no blank line before the assistant turn — its label row in classic mode, or its first content row in grouped mode. The statusline `goal` component sits after `queue` in the default left layout ([Usage → Statusline](#statusline)); an `achieved` goal's `◎ done` stays there until the next ordinary user message is dispatched, then is visually hidden from the statusline (the goal itself remains `achieved` in the Goal panel and `/goal status`); `blocked` stays until you resume or clear it. The Goal panel shows status, objective/done-when/verify, turns, evaluator tokens/cost, latest verdict and verdict history. Goal turns inherit the session's permissions and diff review and add no LLM tool.

Configuration (`goal.*` and `labels.goal_message`) is under [Configuration](configuration.md), the Lua API under [API → Goals](api.md#goals), and the Goal panel keys under [Keymaps](keymaps.md#goal-panel-pigoal).

## Prompt history

Every prompt you submit is recorded (raw, before `@mention` expansion) so you can recall it later, readline-style. Multi-line prompts are stored intact.

| Key | Mode | Action |
| --- | --- | --- |
| `<C-p>` | normal, insert | Recall the previous (older) prompt |
| `<C-n>` | normal, insert | Recall the next (newer) prompt |
| `<Up>` | insert | Recall older — only on the **top** line, so multi-line editing still works |
| `<Down>` | insert | Recall newer — only at the **bottom** line or while already browsing |

Walking up stashes whatever you're currently typing; walking back down past the newest entry restores that draft. Editing the buffer by hand leaves browse mode, so a stray `<Down>` never clobbers your typing. Recall is a no-op while the completion menu is open.

History is scoped **per workspace** — the directory the session runs in (Neovim's cwd for an ordinary session, the checkout for a [worktree session](worktrees.md#what-a-worktree-session-is)). Each workspace keeps its own file under `stdpath("data")/pi/history/` (named by a hash of the normalized cwd, with an `index.json` mapping hash to path), written atomically and surviving restarts. Recalling in one project never shows prompts submitted in another. Configure it under `prompt.history`:

```lua
require("pi").setup({
    prompt = {
        history = {
            enabled = true, -- set false to disable recording/recall entirely
            max = 500,      -- entries kept per workspace; oldest are dropped first
        },
    },
})
```

## Draft persistence

While [prompt history](#prompt-history) remembers what you've *sent*, draft persistence makes sure you don't lose what you're *typing*. The unsent prompt is saved as you edit (debounced) and restored into the prompt the next time Neovim starts — so a crash or restart no longer costs you a half-written message. Like history, drafts are scoped **per workspace** (stored as `<hash>.draft` next to the workspace's history file), so a half-written message in one project never resurfaces in another. Sending or clearing the prompt removes the stored draft. To avoid surprises, a draft is restored at most once per Neovim process (an in-session `:PiNewSession` won't re-restore a stale draft).

Disable it under `prompt.draft`:

```lua
require("pi").setup({
    prompt = {
        draft = { enabled = false },
    },
})
```

## Mentions

You can refer to files and directories anywhere in your prompt with `@path` mentions. Pi expands them just before sending the message:

| Written | Sent to the agent |
| --- | --- |
| `@lua/pi/init.lua` | `[file: lua/pi/init.lua]` |
| `@lua/pi/init.lua#L42` | `[file: lua/pi/init.lua, line: 42]` |
| `@lua/pi/init.lua#L10-40` | `[file: lua/pi/init.lua, lines: 10-40]` |
| `@lua/pi` | `[directory: lua/pi]` |

The file content itself is **not inlined**. Pi assumes the agent has a `read` tool and lets it pull the content on demand. There are two reasons for this:

1. **Inlined code has no context.** Dropping a snippet into the prompt strips it from its surroundings — the agent loses imports, neighboring functions, the rest of the file, the rest of the project. A reference, on the other hand, lets the agent open the file itself and decide how much context it actually needs.
2. **Mentions are usually woven into a sentence.** A typical prompt looks like _"check if the usage of `Foo` defined at @path/to/foo.rs#L5 makes sense in the function at @path/to/fn.rs#L120-150"_. If every mention expanded into an inline code block, the sentence would fall apart and the agent would have to reconstruct what referred to what. Keeping mentions as references preserves the natural flow of the prompt.

Mentions are validated against the filesystem at send time. Paths are resolved relative to the **session's workspace** — the directory its pi process runs in, which is Neovim's cwd for an ordinary session and the checkout's own path for a [worktree session](worktrees.md#what-a-worktree-session-is). A path that lives inside the workspace is rendered relative to it (`@lua/pi/init.lua`), matching how pi resolves the mention, even when Neovim's cwd differs. Anything that doesn't resolve to an existing file or directory is sent through unchanged, so a stray `@todo` in your message stays a stray `@todo`.

Trailing punctuation works the way you'd expect: `(@lua/pi/init.lua)` and `Look at @lua/pi/init.lua.` both expand cleanly without dragging the punctuation into the path.

Your own messages are shown back **as you wrote them**. Pi stores the *expanded* text in the session transcript, so a replayed message (a resumed session, or a compaction rebuild) would otherwise put `[directory: lua/pi]` in the middle of your sentence — and markdown even colours `[...]` as a link reference. The history renders pi's expansion back as `@lua/pi`, `@lua/pi/init.lua#L42`, `@lua/pi/init.lua#L10-40`, and `gy` / `:PiCopy` return that same form, which re-expands when you paste it into the prompt. Fenced code blocks in the message are left byte-identical, since a pasted snippet may contain that syntax on purpose.

While typing, `@mentions` are highlighted in the prompt buffer so you can see at a glance which references will expand. A finished mention is additionally drawn as its glyph plus a compact label instead of the full path — `@lua/pi/init.lua` reads `@󰢱 init.lua` — using the same shortest-unique-trailing-path rule as the [completion popup](#completion) and scoped to the mentions **of this prompt**, never the project file list. The substitution is display only: the path bytes are concealed (an extmark with `conceal = ""`, at `conceallevel = 2`) so those cells collapse, and the glyph plus label is inserted as `inline` virtual text, so the sentence closes up around the label instead of leaving a blank gap where the path was — the buffer text, a yank, the sent message and the transcript all still carry the real path. The mention your cursor is inside (or at either end of) — the path or its `#L12-20` suffix — keeps its real path so you can edit it, the `@` and any `#L12-20` suffix are never concealed and always stay visible, and a label is drawn only when it is not wider than the path it replaces, so a line never grows. Concealing needs both `conceallevel >= 2` in the window showing the prompt and — on the cursor line — the current mode's letter in `'concealcursor'`: π sets the pair on every chat window, and a window left at `0`, or one whose `'concealcursor'` does not cover the mode you are in, deliberately gets no label on the affected line rather than the path drawn twice — see [Troubleshooting](troubleshooting.md#the-mention-label-does-not-appear). [Dynamic mentions](#dynamic-mentions) (`@git-diff`, `@quickfix`, a custom `mention_providers` entry) keep the plain highlight and get no label, because they are not paths. `completion.prompt_labels = false` turns the label off; `completion.compact_paths = false` turns it off too, since there is no compact label left to draw. See [Configuration](configuration.md) and [Highlight groups](highlight-groups.md#-mention-completion).

`:PiSendMention` inserts an `@mention` for the current buffer at the cursor position in the π prompt, opening the chat if needed. In normal mode it mentions the buffer as a whole; in visual mode (or with a `:'<,'>PiSendMention` range) it mentions just the selected lines. The command handles spacing around the insertion so you don't end up with double spaces or missing separators. It's also exposed as `pi.send_mention(args, opts)` from Lua — see the [Keymaps](keymaps.md) example for typical bindings.

> [!TIP]
> Because `@mentions` expand to `[file: ..., line: ...]` / `[file: ..., lines: ...]`, it's worth teaching the agent to re-read the exact reference before answering. Consider adding the following to your global `AGENTS.md` (or equivalent):
>
> ```md
> ## File and line references
>
> When the user references a file with `[file: ...]` and a specific line or line range, you must re-read that exact reference immediately before answering, even if the file was read earlier in the conversation.
> ```

## Dynamic mentions

Some context is not a file — it is generated on demand: the current diff, recent commits, LSP errors, the quickfix list. Dynamic mentions materialize that state and attach it to the message when you send it:

| Mention | Attached content |
| --- | --- |
| `@git-diff` | `git diff HEAD` output (staged + unstaged changes), fenced as `diff` |
| `@git-log` | `git log --oneline -20` (recent commits) |
| `@lsp-errors` | all LSP diagnostics with ERROR severity, as `path:lnum:col: message` lines |
| `@quickfix` | the current quickfix list (title + `path:lnum:col: text` entries) |

The two git providers run in the **session's workspace**, not Neovim's cwd: `@git-diff` in a [worktree session](worktrees.md#what-a-worktree-session-is) shows that checkout's changes, which is precisely what the agent is working on.

Unlike file mentions, a dynamic mention is lifted out of your sentence: its content is appended to the end of the message as a fenced `<context>` block. _"review @git-diff please"_ reaches the agent as `review please` followed by a block with the actual diff. A mention whose provider produces nothing (clean tree, empty quickfix, no errors) vanishes silently. Mentioning the same provider twice attaches it only once.

Dynamic mentions appear in `@`-completion ahead of file matches and are highlighted in the prompt exactly like file mentions, but they get no compact label there — the label only ever replaces a path (see [Mentions](#mentions)).

You can register your own providers — any `name → function returning text` pair becomes an `@name` mention:

```lua
require("pi").setup({
    mention_providers = {
        todos = {
            fn = function()
                return vim.fn.system("grep -rn TODO src/")
            end,
            description = "open TODOs in src/", -- shown in the completion menu
            lang = "text", -- fence language for the attached block (optional)
        },
        -- plain functions work too
        branch = function()
            return vim.trim(vim.fn.system("git branch --show-current"))
        end,
    },
})
```

Output is trimmed and capped at 256 KB per provider (larger payloads are truncated with a marker). A provider that errors never breaks the send — the failure is reported as a warning and the mention attaches nothing.

## Slash commands

Slash commands mostly come from the **pi backend**, not from pi2.nvim; a handful are handled by the frontend itself (see below). The backend covers three sources:

- **Extension commands** — registered by pi extensions (e.g. `/permission-toggle-auto-accept`).
- **Prompt templates** — reusable prompt snippets, expanded server-side before being sent to the LLM.
- **Skills** — invoked as `/skill:name`, also expanded server-side.

pi2.nvim fetches the available command list from the running session over RPC and refreshes it periodically, so the set of `/commands` you can use depends on which extensions, templates, and skills the backend has loaded for the current session. Commands the frontend handles itself are added to that list locally, so they complete even before the backend list has been fetched.

To invoke a command, type it on the **first line** of the prompt:

```
/permission-toggle-auto-accept
```

Arguments, if the command takes any, follow on the same line:

```
/some-command arg1 arg2
```

Only the first line is recognized as a command — everything else in the same message is treated as plain prompt text. This is a [pi backend convention](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/rpc.md#get_commands), not a pi2.nvim restriction. If you want a command and a regular prompt to take effect together, send them as two separate messages.

Several commands are handled locally instead of being sent: a bare `/new` starts a fresh conversation, a bare `/tree` opens the [session tree navigator](sessions.md#session-tree-navigation-pitree) (`:PiTree`), a bare `/fork` opens the [fork picker](sessions.md#fork-and-clone) (new session from a past user message), a bare `/clone` duplicates the current branch into a new session, a bare `/loop` opens the interactive [Loop Builder](#loop-builder-form) form, and `/loop <args>` starts (with an optional prompt, or the project/user `.pi/loop.md` default when omitted) or manages [timed loops](#loops) (a prompt starting with a reserved `/loop` subcommand word must be started with `:PiLoop start`). `/goal` is registered by the bundled goal extension and integrated by π²'s frontend: bare `/goal` opens/focuses the Goal panel, `/goal edit` opens the Goal form, and the remaining forms manage the session's [goal](#goal) — see [Goal → Commands](goal.md#commands).

All five are part of the prompt's `/` completion alongside the backend commands, with source metadata `local` and a one-line description. A backend command of the same name always wins the dedupe: `/tree` normally shows the bundled tree extension's own entry (`tree.enabled`, on by default), and the local entry is only the fallback for when that extension is disabled or the command cache is still empty. `/new` is recognized after trimming surrounding whitespace; the frontend intercepts `/tree`, `/fork` and `/clone` only as the bare command (so `/tree <entryId> ...` still reaches the backend extension when enabled), while `/loop` takes the arguments described under [Loops](#loops).

That said, this only applies to the explicit `/command` invocation path. Skills in particular are surfaced to the model as part of the system context: per the [Agent Skills spec](https://agentskills.io/specification), each skill's `name` and `description` are loaded at startup for _all_ available skills ("progressive disclosure"), and the full `SKILL.md` body is only loaded once the model decides to activate that skill. As a result, most models will pick up the right skill even when you _mention_ it inline ("please use the `commit` skill to write the message"), without you having to invoke `/skill:commit` explicitly. How reliably this works depends on the model and on how much other context it's juggling, so for anything load-bearing it's still safer to invoke the command explicitly on the first line.

While typing, the prompt buffer highlights `/commands` in real time, but **only if the command name actually matches one in the backend's command list or one of the frontend-local commands**. If you don't see the highlight, either the command doesn't exist, you have a typo, or the cache hasn't been populated yet (it's fetched the first time the chat opens and refreshed every 30 seconds).

You can also invoke a command programmatically from Lua, without going through the prompt buffer:

```lua
require("pi").invoke("/permission-toggle-auto-accept")
-- the leading slash is optional:
require("pi").invoke("permission-toggle-auto-accept")
```

This is useful for binding commands directly to keymaps:

```lua
vim.keymap.set(
    "n",
    "<Leader>pt",
    function()
        require("pi").invoke("/permission-toggle-auto-accept")
    end,
    { desc = "Pi toggle auto-accept" },
)
```

Note that `pi.invoke` requires an active session — if no chat is running for the current tab, it will warn and do nothing.

## Completion

The π prompt buffer ships with completion for `@mentions`, `/commands` and `/loop` / `/goal` arguments out of the box. Two integrations are provided:

**1. Built-in `completefunc` (always on).** Every π prompt buffer has a `completefunc` set, so completion works without any extra configuration. If you don't use a completion plugin, trigger it manually in insert mode with:

```
<C-x><C-u>
```

This is the default Vim user-defined completion key. It will:

- Complete `@path` mentions against the project files of the session's workspace (resolved relative to the session cwd, so a [worktree session](worktrees.md) completes against its checkout), plus [dynamic mention providers](#dynamic-mentions) (`@git-diff`, `@git-log`, `@lsp-errors`, `@quickfix`, and any custom `mention_providers`) ahead of file matches.
- Complete `/commands` against the backend's command list plus the frontend-local commands (`/new`, `/tree`, `/fork`, `/clone`, `/loop`) — but only when the cursor is on the first line of the prompt and that line starts with `/`. `/goal` is not a frontend-local command: it is registered by the bundled goal extension, so it arrives with the backend's command list.
- Complete `/loop` arguments after `/loop ` on the first line when you invoke `<C-x><C-u>` — interval/duration presets, start-option prefixes and their values (including `context=fresh|reuse`, default from `loop.context` and marked in the hint), management subcommands and active loop ids — with short hints in the popup's `menu`/`info`. Already-used options and incompatible combinations are filtered out, and argument completion stops once the prompt text begins; `@mention` completion takes over there. See [Loops → Commands](#commands).
- Complete `/goal` arguments after `/goal ` on the first line — the subcommands (`pause`, `resume`, `clear`, `edit`, `history`, `status`) and flags (`--done`, `--turns`, `--tokens`, `--cost`, `--time`, `--verify`) with short hints in the popup's `menu`/`info`; completion stops once objective text starts.

The completion popup shows source metadata for `/commands` (`extension`, `prompt`, `skill`, `local`) and the command description when available; `/loop` and `/goal` argument candidates also carry a short description/hint (the built-in popup's `menu`/`info`, blink.cmp's `labelDetails.description`). The frontend-local `/loop` command's description is `Start a timed loop (opens a form without arguments)`.

**2. `blink.cmp` source (optional).** If you use [blink.cmp](https://github.com/Saghen/blink.cmp), pi2.nvim ships a source at `pi.completion.blink` that integrates natively with the blink popup, including auto-trigger on `@`, `/`, and `.`. It provides the same `/loop` argument completion as the built-in `completefunc` — interval/duration presets, option prefixes and values (including `context=fresh|reuse`, default from `loop.context` and marked in the hint), management subcommands and active loop ids — showing hints via `labelDetails.description`, with the same used-option and incompatible-combination filtering and the same stop once the prompt text begins. It also offers `/goal` argument candidates (subcommands and flags with descriptions). After `/loop `, blink's menu appears when you keep typing keyword characters of an argument name (e.g. `pa`) or invoke its manual completion key (e.g. `<C-Space>`); after accepting an option such as `pace=`, keep typing value characters or trigger completion manually for value candidates. Scope it to the π prompt filetype with `per_filetype` so it doesn't interfere with completion in your regular files:

```lua
require("blink.cmp").setup({
    sources = {
        per_filetype = {
            ["pi-chat-prompt"] = { "pi" },
        },
        providers = {
            pi = { name = "Pi", module = "pi.completion.blink" },
        },
    },
})
```

Other completion plugins (nvim-cmp, etc.) aren't shipped as first-class sources, but they can usually bridge the built-in `completefunc` via their `omni`/`completefunc` source adapters. If you'd like a native source for another plugin, please open an issue.

### Labels and directory order

Both popups label a candidate the same way, and it is rarely the full path. A query that ends with `/` lists the matching **directories before the files** — `@lua/` puts `lua/pi/` above `lua/a.lua` — while any other query keeps the plain match order. A directory item always carries its trailing `/` in the inserted text, so accepting `@lua/pi/` already scopes the next level of completion instead of leaving a partial name to finish. Accepting a candidate replaces the whole `@query` from the `@` to the cursor, even for a fuzzy hit whose typed prefix does not literally match the full path: `@cliprox/` selecting `cli-proxy-api/values.yaml` becomes `@cli-proxy-api/values.yaml` instead of appending a second mention.

Each candidate is labelled with a glyph plus the **shortest unique trailing path**: a basename that occurs once in the candidate list is just `init.lua`, and two candidates that share a basename grow one parent segment at a time — `pi/init.lua` and `ui/init.lua`, and only a pair that still collides grows another parent, up to the whole path. The prefix a label dropped is the item's detail: blink.cmp shows it right-aligned (`labelDetails.description`), and the built-in `<C-x><C-u>` popup puts it in the `menu` column as `[Pi] lua/`, displaying the item's `abbr` while inserting the unchanged `@lua/init.lua` (`word`). The label itself does not repeat the `@`; insertion still does. Fuzzy matches deliberately keep the full path so you can see why they matched.

Fuzzy `@` hits are **scored**, not taken in whatever order the file cache happens to hold them. A **basename tier** (which scores a candidate on its file name alone) and a **whole-path tier** (which scores the whole path) feed **one** bounded window, so the popup keeps the **best 100** matches instead of the first 100 — a full window does not shut the whole-path tier out, and the basename tier's edge is the name bonus its hits carry, not the turn it takes first. Every matched byte earns a bonus — more of it when the match starts a path segment just after `/`, follows `-`, `_` or a space, steps over a camelCase hump, or follows a `.` — and a consecutive match is worth extra while a gap between two matches is paid back in proportion to its length. The alignment those bonuses are read at is found the fast way rather than by trying every fit: a match is scored by the better of a left-to-right and a right-to-left pass, so a hit that only lines up on a segment start from the right still wins its bonus; this is a fast approximation, not an exhaustive search, so a path whose best fit needs both a late start and a late end can still score below it. That is what lets a hit in the basename, `lua/pi/ui/chat/input.lua` for `@input`, outrank the same letters buried deep in a long path. Ties go to the shorter path first, then to plain alphabetical order. Matching is **smart-case**: a query with an uppercase byte in it is case-sensitive, a lowercase one is not, so `@init` still finds `INIT.md` while `@INIT` no longer matches `init.lua`. A query without a `/` may also offer **directories**, which is how `@chat` lists and ranks `lua/pi/ui/chat/` above the files inside it, and accepting it inserts the trailing slash; a query *with* a `/` is navigation, so its directories still come from the prefix pass described above. A directory whose own name is exactly what you typed is always offered, even when an ancestor level already matched the prefix — `@x` can list both `xylophone/` and `xylophone/src/x/` — while a level the prefix pass already lists is not repeated.

**Ordering is only guaranteed in the built-in popup.** `<C-x><C-u>` shows the ranked list in exactly the order π² returns it, so that is where the dense ranking above is what you see. blink.cmp sorts a source's items with its own fuzzy match score before it ever looks at the `sortText` π² sets, so in blink that key only breaks exact ties: the directory-first `score_offset` and the label/detail are the ordering hints that reliably survive there, not the score rank. Both popups still offer the same matches — the same best 100, with the same labels and details — but a group of closely scoring candidates can come out in a different order in blink, and that is blink's scoring, not a different match set. π² does not touch blink.cmp's sort configuration.

Glyphs come from [nvim-web-devicons](https://github.com/nvim-tree/nvim-web-devicons) when it is installed, then [mini.icons](https://github.com/echasnovski/mini.icons), then a built-in extension table; a directory always gets the built-in folder glyph. A Nerd Font is assumed, and the popup and the [prompt label](#mentions) use the same one.

Everything here is configurable and on by default: `completion.dir_first = false` restores the match order for a trailing-slash query, `completion.compact_paths = false` labels every candidate with its whole path and no detail, and `completion.icons = false` drops the glyph and the space after it. See [Configuration](configuration.md) and [Highlight groups](highlight-groups.md#-mention-completion).

## Attachments

π supports image attachments. Anything you attach is queued in the dedicated **attachments panel** (`pi-chat-attachments`) below the prompt and sent along with your next message as base64-encoded image data. Each entry shows the image's byte size (e.g. `󰫮 shot.png (1.2 MB)`) — the size of the data that will actually be sent.

Supported formats: `png`, `jpg`/`jpeg`, `gif`, `webp`, `svg`.

A single attachment is capped at 25 MB (decoded); larger files are rejected with an error instead of being read into memory.

There are three ways to attach an image:

**1. From a file path** with `:PiAttachImage`:

```vim
:PiAttachImage path/to/screenshot.png
```

The path is resolved relative to the current working directory. Also exposed as `pi.attach_image(path)` from Lua.

**2. From the clipboard** with `:PiPasteImage`:

```vim
:PiPasteImage
```

This requires [`HakonHarnes/img-clip.nvim`](https://github.com/HakonHarnes/img-clip.nvim) and a system clipboard tool (`pngpaste` on macOS, `xclip` on X11, `wl-paste` on Wayland). Clipboard images are auto-named `cb-image-1.png`, `cb-image-2.png`, and so on. Also exposed as `pi.paste_image()` from Lua.

You normally don't need the command: with `prompt.paste_image = true` (the default), π wraps Neovim's global paste handler (`vim.paste`) and inspects anything pasted into the prompt. If the clipboard holds an image, it is attached automatically and the text paste is cancelled; any other paste is inserted as usual (after rewriting terminal CSI-u newline aliases — see [Prompt](#prompt)). This works for GUI paste (`nvim_paste`, e.g. `<D-v>`/`<C-v>` in Neovide). In a plain terminal the system paste shortcut is handled by the terminal itself and only delivers text, so an image-only clipboard may not trigger it — there, use `:PiPasteImage` (or map a key to `pi.paste_image()`) explicitly. Set `prompt.paste_image = false` to disable the image interception entirely; CSI-u newline rewriting in the prompt still runs.

**3. By drag-and-drop**, by dragging an image file into the π prompt buffer from your OS file manager. π intercepts the drop, recognizes it as a file path with a supported image extension, and adds it as an attachment instead of pasting the path as text. Plain-text pastes are not affected.

### Image compression

With `prompt.image_compress.enable = true` (the default), attachable images (`png`/`jpeg`/`webp` — `svg` and `gif` are never touched) are compressed asynchronously before they are queued: downscaled to `max_dimension` on the longest side (default 1568px, matching common provider recommendations) and, optionally, re-encoded (`format`) at a given `quality`. The size shown in the attachments panel is the post-compression size — what will actually be sent. Compression never makes things worse: if the result would not be smaller than the input, the original is attached instead.

The work is done by an external tool, probed in order `sips` (built into macOS) → `magick` (ImageMagick) → `ffmpeg`. With none of them available the original image is attached silently; a failed compression attaches the original with a warning. By default dropped/attached files are compressed too — set `scope = "clipboard"` to only compress clipboard pastes.

Once attached, items appear in the attachments panel with an icon, the filename, and the byte size. To remove an entry, focus the attachments panel, put the cursor on the line you want to drop, and press `dd` or `x`. Both buffer-local mappings remove the item under the cursor.

Attachments are cleared automatically when the message is sent. If you want to discard the queue without sending, just delete each entry with `dd`/`x`.

### Vision fallback

When the current main model does not support image input, attached images cannot be sent as-is. With `vision.model` set to a vision-capable `"provider/modelId"`, π routes the images through that model before the agent turn starts:

> **Requires pi 0.81.0+** (0.81–0.83.x via the `provider.streamSimple()` fallback path, validated on 0.83.0; 0.84.0+ uses `ModelRegistry.complete()`). On older pi versions nothing crashes — every image submission fast-fails with a `[pi-vision] …` error notification and the prompt is restored (see [Health & debugging](troubleshooting.md)).

1. The main model (text-only, bounded recent context) writes one short, task-focused description instruction based on your message and the conversation so far.
2. All attached images plus that instruction go to the configured vision model in a single batched call.
3. The description replaces the images in your message; the agent reads it as part of your turn.

While this runs, the history shows a pending preview row (`labels.vision_pending`) and the statusline a spinner with `vision.status_message` (default `Describing images…`; `%s` expands to the vision model id); the final render is your original text followed by a collapsible vision block (header + model id + description, auto-collapsing like tool blocks). On replay the block is re-rendered from the stored message.

**Fast-fail semantics**: there is no silent fallback. If the configured model cannot be resolved, does not support images, or either model call fails, the submission is aborted — nothing is sent — you get a `[pi-vision] …` error notification, and the prompt text and attachments are restored so you can retry. When the main model already supports images (or `vision.model` is unset), attachments pass through untouched.

The fallback also covers the agent itself: when the main model cannot see images and the agent uses the `read` tool on an image (e.g. a screenshot it just took), pi would normally replace the image with an "omitted" note and the agent stalls. The bundled extension replaces that tool result with a vision-model description instead, so the agent reads a successful description. On failure the original note is kept (a tool call cannot be aborted) and you get a `[pi-vision] …` notification. Note `read` renders inline, so the description is visible to the model but not expanded in the history.

Both model calls are **accounted for** in `:PiSessionStats`: the input-hook path persists a custom entry that π² aggregates under an `Extensions` section (see [Session stats](#session-stats-pisessionstats)), and the `read`-tool path returns the combined usage on the tool result — pi persists it and counts it in footer, `/session` and the session totals, and the cost breakdown shows it as a `vision/<model>` row.

The main model is told about both paths ahead of every turn: while it cannot see images and `vision.model` is set, the extension appends a short, **byte-constant** note to the system prompt. The note states that attached images arrive as a `<pi-vision>` description block (answer as if you saw the image), that `read` on an image file returns a text description (call it on screenshots), and that the model must never claim it cannot see images or mention the mechanism to you — so pasted images get answered directly and screenshots get proactively read. The note is rebuilt per turn: it disappears as soon as the main model supports images or `vision.model` is unset, it survives compaction (the system prompt is not part of the summarized conversation), and because the text is byte-identical on every submission it does not invalidate pi's prompt cache.

The bundled extension and its model reference are injected when the RPC process spawns; the reference itself travels through a runtime file that the extension re-reads on every submission, so a live `require("pi").setup({ vision = { model = ... } })` also applies to chats that are already open.

```lua
require("pi").setup({
    vision = {
        model = "google/gemini-2.5-pro", -- configured ⇒ enabled
    },
})
```

## Zen mode

Zen mode is a full-screen overlay that promotes the π prompt to a centered floating window over a dimmed backdrop. The history, attachments, and the rest of your editor disappear behind the backdrop, leaving only the prompt visible. It's the right mode when you need to compose a long message — a multi-paragraph spec, a detailed bug report, a planning brain dump — without the rest of the UI distracting you.

While zen is active:

- The prompt is centered horizontally and spans the full editor height.
- Width comes from `zen.width` (in columns); if unset, π falls back to your `'textwidth'`, then to 80.
- You can't accidentally navigate away — π bounces focus back to the prompt if you try to leave it. Floating windows like dialogs and completion popups are still allowed.
- The geometry auto-recomputes on `VimResized`.
- Submitting (`<CR>` / `<A-CR>`) automatically exits zen and returns you to the normal chat layout.

### Configuring zen keys

Zen mode has **no default keymap** — you have to opt in by setting at least `zen.keys.toggle`. Optionally, you can also set `zen.keys.exit` to bind extra keys that only exit zen (the toggle key always works for both directions).

```lua
require("pi").setup({
    zen = {
        -- Optional: width in columns. nil = textwidth, then 80.
        width = 100,
        keys = {
            -- Toggle: enters zen when inactive, exits when active.
            toggle = { "<M-z>", modes = { "n", "i" } },
            -- Exit-only: any of these keys leaves zen but doesn't enter it.
            exit = {
                { "<Esc>", modes = "n" },
            },
        },
    },
})
```

The toggle key is registered as a permanent buffer-local mapping on the prompt buffer. Exit keys are bound only while zen is active, and any pre-existing buffer-local mappings on the same `lhs` are saved and restored when zen exits, so they don't get clobbered. See [Key specs](keymaps.md#key-specs) for the format of `zen.keys.toggle` / `zen.keys.exit` values.

## Statusline

π renders a configurable status line pinned to the bottom of the prompt buffer. It's where session-level info lives — current model, thinking level, context usage, token counts, cost, pending attention, auto-compaction state, the busy spinner, and anything else you want to surface from your extensions.

The layout is split into **left**, **center**, and **right** groups. Each group is just an array of items, and items can be:

- **A built-in component name** — a string matching one of the built-ins listed below.
- **A literal separator** — any other string, rendered between two _visible_ components as-is. If the next component is hidden, the separator is dropped too, so `{ "a", "  ", "b" }` automatically collapses to just `a` when `b` has nothing to show.
- **A custom component function** — `function(state) -> string|chunks|nil`. See below.

```lua
require("pi").setup({
    statusline = {
        layout = {
            left   = { "context", "  ", "cost", "  ", "attention", "  ", "queue" },
            center = { "spinner" },
            right  = { "model", " · ", "thinking" },
        },
    },
})
```

The **center** group is centered in the window and has placement priority: when the window is too narrow for everything, the left/right groups are truncated into whatever space remains on either side of the center. With no visible center component, the layout falls back to plain left/right behavior (left has priority; right is truncated first).

### Built-in components

| Name | Example output | When it's visible |
| --- | --- | --- |
| `tokens` | `↑3.8k ↓58k` | Total input/output tokens used this session |
| `cache` | `R7.2M W416k` | Total prompt-cache read/write |
| `cost` | `$7.665` | Session cost is greater than zero |
| `context` | `63.9%/200k` / `?/200k` | Current context window usage — percentage + total. Deliberately text-free: the compaction distance lives on the `compaction` marker. It reads `?/200k` while the context is unknown — before the first response, and after a compaction until a response lands, because the retained tail's usage describes the pre-compaction prompt (the same reading pi's own footer and `:PiSessionStats` show) |
| `compaction` | `󰏗` / `󰏗 37k` | Auto-compaction is enabled — the same icon as the compaction summary label. With `countdown` on it also carries the distance to pi's automatic compaction threshold — see [Compaction countdown](#compaction-countdown) |
| `attention` | `󰵚` / `󰵚 2` / `󰆆` | There's at least one pending attention request. `󰆆` (the `hidden_icon`) means every one of them was minimized — an [`ask`](ask.md) closed with `q` keeps the model blocked, but nothing reopens it on its own except `:PiAttention` |
| `model` | `deepseek-flash` / `deepseek-flash@cpa` | A model is active. Under the default `provider = "ambiguous"`, ambiguity detection attaches a `@<alias>` suffix when the same model id is served by several providers (or `@<alias>:<host>` when one provider serves it through several base URLs); `provider = "always"` attaches `@<alias>` unconditionally without a host suffix, and `"never"` keeps the bare id. Aliases come from `provider_aliases` — see the `provider` option below. The suffix is soft-dropped first on narrow windows |
| `thinking` | `max` / `off` | The current model supports reasoning. Shows the active level as its full lowercase word (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`), coloured per level by default; no icon unless enabled |
| `spinner` | `⠋ Working… 12s · Thinking` | The agent is busy. The elapsed figure counts from the start of the run (the first `agent_start`) and keeps counting across mid-run status changes — compaction, retries, and the resumed `agent_start` after compaction — resetting only when the run ends. Switching the tab UI to a session that is still running in the background (parent ↔ child, or sibling children) continues that same clock; it does not restart at the moment you switch. While two or more concurrent tool calls are running it appends `· N tools` (`⠋ Working… 12s · 2 tools`) and pushes the change promptly rather than waiting for the next spinner tick; a lone running tool is left unannotated. While the double-<Esc> abort gesture is armed, the hint temporarily replaces the spinner; an `Aborted` confirmation outranks both |
| `queue` | `⏵ 2` | There are pending steer/follow-up messages |
| `loop` | `↻ 2 active · running` / `↻ 2 active · 1 paused` / `⏸ 2 paused` | Active timed loops in the current session ([Loops](#loops)): running loops win the label, otherwise waiting loops (with paused count appended), otherwise all paused. Hidden when there are no loops; glyph from `labels.loop_message` (`↻`), all-paused uses `⏸`. |
| `goal` | `◎ 3/100` / `◎ 3` / `◎ 3/100 ⏸` / `◎ 3/100 ⏸ tokens` / `◎ done` / `◎ blocked` | The current session's [goal](#goal). Hidden with no goal. Active shows the turn count (`turns_used/max_turns`; just `turns_used` when `max_turns = 0`), paused appends `⏸` (followed by the exhausted budget dimension when one is recorded), `achieved` shows `done` until the next ordinary user message is dispatched, then is visually hidden from the statusline (the goal remains `achieved`; see [Goal](#goal)), `blocked` shows `blocked` and stays until resume/clear; glyph from `labels.goal_message` (`◎`). Highlighted `PiGoalStatus` / `PiGoalStatusPaused` / `PiGoalAchieved` / `PiGoalBlocked`. |

The default left layout is `context`, `attention`, `queue`, `goal`, `loop`, `compaction`. Any component that has nothing to show returns `nil` and is silently skipped (along with its adjacent separator).

### Component config

Per-component options live under `statusline.components.<name>`:

```lua
statusline = {
    components = {
        -- Every built-in takes an `icon` prefix. Set to `false` to disable.
        -- `compaction` is the auto-compaction marker. `countdown` hangs the
        -- distance to pi's automatic compaction threshold off it:
        -- `false` (default) keeps the marker alone, `true` always shows the
        -- distance, `"near"` shows it only once the context reaches `near`
        -- percent of that threshold.
        compaction = { icon = false, countdown = false, near = 80 },

        -- `model` can disambiguate providers: with the default
        -- `provider = "ambiguous"`, ambiguity detection attaches an `@<alias>`
        -- suffix (e.g. `deepseek-flash@cpa`) whenever the same model id exists
        -- under several providers, or `@<alias>:<host>` when one provider
        -- serves the id from several endpoints. "always" attaches `@<alias>`
        -- unconditionally (no host suffix), "never" keeps the bare id. The
        -- suffix is soft-dropped first on narrow windows, and `provider_aliases`
        -- shortens provider ids (unmapped providers use the full id; a
        -- colliding alias falls back to the full id).
        model = {
            icon = false,
            provider = "ambiguous",
            provider_aliases = { cliproxyapi = "cpa" },
        },

        -- `context` supports warning / error thresholds as percentages
        -- of the model's context window. When crossed, the value is
        -- rendered in `PiStatusLineWarning` / `PiStatusLineError`.
        context = { icon = "", warn = 70, error = 90 },

        -- `cost` supports the same thresholds as raw numbers.
        -- cost = { icon = "", warn = 5, error = 10 },

        -- `attention` can show a numeric counter instead of the icon, and
        -- swaps the icon for `hidden_icon` once every pending request of the
        -- tab was minimized (an ask closed with `q`).
        attention = { icon = "󰵚", hidden_icon = "󰆆", counter = false },

        -- `thinking` shows the active level as a full lowercase word, coloured
        -- per level by default (`colored = true`), with customizable
        -- `levels` (`icon`, `text`, `hl` overrides still work; icons are off
        -- unless set here or on `thinking.icon`):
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
    },
},
```

### Custom components

A custom component is a function that receives the current statusline state and returns either a string, a list of styled chunks, or `nil` to hide itself:

```lua
---@param state pi.StatusLineState
---@return string|string[][]|nil text
---@return string?             hl
local function my_component(state)
    -- ...
end
```

Chunks are `{text, hl}` pairs. A third chunk field can mark a chunk as **soft** — decorative content that is dropped first when the window grows too narrow. The built-in `model` component marks its provider suffix this way, so on a small window the attached `@<alias>` suffix disappears before the model id, the `thinking` value, or anything else is touched. Separators between components are skipped rather than cut mid-text, and the last hard truncation ends with an ellipsis `…`. Custom components can use the soft flag the same way:

```lua
return {
    { "claude-x", nil },
    { "@anthropic", "PiStatusLineDim", true }, -- soft: dropped first
}
```

The `state` table exposes everything the built-ins see — model info (`state.model_id`, `state.model_provider`, and `state.model_ambiguity_suffix` — the `@<alias>` or `@<alias>:<host>` suffix computed from provider/endpoint ambiguity independently of the `provider` display mode, and `nil` when the model is unambiguous; the `model` component displays it under the default `provider = "ambiguous"`, computes its own `@<alias>` unconditionally under `"always"`, and hides suffixes under `"never"`), thinking level, token totals, cost, context usage, a `state.extensions` map of per-extension status values (populated via the RPC `setStatus` call from extensions), plus the busy/queue status: `state.busy` (spinner display model: `frame`, `text`, `elapsed`, `thinking`, and `tools` — the number of running tool calls from 2 up, `nil` for 0 or 1), `state.queue_count`, `state.abort_hint`, and `state.aborted_notice`.

Drop a custom component anywhere in the layout array. For example, surfacing a status from an extension:

```lua
statusline = {
    layout = {
        left = {
            "context",
            "  ",
            function(state)
                if state.extensions["permission"] then
                    return "󰐌", "PiStatusLineOn"
                end
            end,
            "  ",
            "attention",
        },
        right = { "model", " · ", "thinking" },
    },
}
```

Return shapes:

- `"some text"` — single chunk, default highlight (`PiStatusLine`).
- `"some text", "MyHl"` — single chunk with an explicit highlight group.
- `{ { "part1", "Hl1" }, { "part2", "Hl2" } }` — multiple chunks with per-chunk highlights.
- `nil` — hide the component (and any adjacent separator).

## Session stats (`:PiSessionStats`)

`:PiSessionStats` opens a floating dashboard with the current session's numbers. The data comes from three RPC calls — `get_session_stats` (aggregates), `get_entries` (the full entry list, used for the per-model cost breakdown) and `get_state` (the session display title, `sessionName`) — so it works for any session state, including resumed ones.

Extension-side LLM calls that bypass the agent loop (the bundled vision extension's description calls) are reported through two channels. The `read`-tool path returns its usage on the tool result, which pi itself persists and counts — it lands in the Cost section as a `vision/<model>` row and it is part of the header total (pi's own footer and `/session` show it too). The Cost-section row also appends the image count (`vision/<model>  $0.011 ██████████ 100% · 1 image`), while the `Extensions` row shows the attached-images count. The attached-images path records a custom entry that pi never counts itself, so it appears below Cost in an `Extensions` section — `vision/<model>  $0.012 · 45.2k tokens · 3 calls · 5 images` — deliberately kept out of the header total so `Cost` stays exactly comparable to pi's `/session` panel. Sessions that predate this accounting simply have no such rows.

```
┌─ Pi Session Stats ────────────────────────────────┐
│ Title Fix flaky tests                             │
│ File  ~/.local/share/pi/sessions/abc123.jsonl     │
│ ID    abc123                                      │
│                                                   │
│ Messages                                         │
│   User 5 · Assistant 7 · Tools 12 calls / 11 res  │
│                                                   │
│ Tokens                                           │
│   Input    50k                                   │
│   Cached   40k  (42.1% hit)                      │
│   Uncached 55k  (incl. 5.0k writes)              │
│   Output   10k                                   │
│   Total    105k                                  │
│                                                   │
│ Cost  $0.450                                     │
│   deepseek/deepseek-chat       $0.281 ██████░░░░  │
│   anthropic/claude-3.5-sonnet  $0.148 ███░░░░░░░  │
│   Tools/summaries              $0.021 ░░░░░░░░░░  │
│   Cache re-billed  $0.012  (12k tokens, 3 miss…   │
│                                                   │
│ Context                                           │
│   60k / 200k                                      │
│   █████░░░░░░░░░░░  30.0%                         │
└───────────────────────────────────────────────────┘
```

Sections:

- **Identity** — session display title (60 characters max; the backend `sessionName`, falling back to the first user message, then `(unnamed)`), session file (truncated) and ID.
- **Messages** — user/assistant/tool call counts.
- **Tokens** — input/output/total; when the provider reports cache activity, the prompt is split into `Cached` (with hit rate) and `Uncached` (including cache writes).
- **Cost** — the total, plus a per-model breakdown: each assistant response is attributed to its actual `provider/responseModel` (so mid-session model switches show up), and tool results / compaction / branch summaries land in a shared `Tools/summaries` bucket. Bars are proportional to the total. When entries are unavailable (e.g. `get_entries` fails) the panel degrades to the aggregate view without the breakdown.
- **Cache re-billed** — prompt tokens that were in the previous turn but were re-billed instead of served from cache (pi's cache-waste computation), with the extra dollars when the session data reports cache-read pricing.
- **Context** — current context-window usage with a threshold-colored bar (yellow above 70%, red above 90%, like the statusline `context` component); shows `?` until the first response after a compaction.

The command is a silent no-op without an active session. `q`/`<Esc>`/`<CR>` close the panel; closing any of the panel's windows closes the rest.

### Compaction countdown

The `context` component answers "how much of the window is used" and nothing else — it never grows a suffix. "How long until pi compacts on its own" is a separate reading on a separate component, the auto-compaction marker (`statusline.components.compaction.countdown`):

```lua
statusline = {
    components = {
        -- false (default): 󰏗      — the marker alone, the pre-countdown display
        -- true:            󰏗 37k   — the distance, always
        -- "near":          󰏗 37k   — the distance only once the context reaches
        --                     `near` percent of the threshold (default 80)
        compaction = { icon = false, countdown = false, near = 80 },
    },
}
```

```
󰏗 37k          the context has 37k tokens of room before pi compacts on its own
󰏗 now          at or past the threshold: pi compacts at its next check — before a new prompt, between tool turns within a run, or after a run ends (not mid-turn on the spot)
󰏗 !            keep ≥ budget — see the warnings below
󰏗 ?            a compaction setting is invalid — see the warnings below
󰏗              auto-compaction is off, or no budget is known (nothing to count)
```

`countdown = "near"` is the middle ground: the number appears only when it is about to matter, so a comfortable session keeps the one-glyph statusline. A narrow window truncates the number before anything else of the left group is cut, and the marker disappears together with the rest of the left group when nothing fits.

The distance is `window - reserveTokens` (pi's `compaction.reserveTokens`, default 16384) minus the live occupancy, resolved from pi's own settings files (`~/.pi/agent/settings.json` and the session checkout's `.pi/settings.json`, including `compaction.modelOverrides` for the current `provider/modelId`). The files are read lazily and cached by their size+mtime stamp, so the countdown never touches the session-start path and picks an edit up on the next refresh. That refresh only moves the countdown's own reading: a running pi session does not re-read externally edited settings (they are merged into memory when the session starts), so a settings edit takes effect in pi only in a new session, after `/reload`, or after pi restarts — unless it came from pi's own write (e.g. `set_auto_compaction`), which updates the running snapshot directly.

pi accepts any non-negative safe integer (`Number.isSafeInteger`) for `reserveTokens` / `keepRecentTokens`: `reserveTokens: 0` is legal (the threshold is the whole window) and `keepRecentTokens: 0` is legal (no tail kept; `keepRecentTokens` decides only how much tail a compaction retains, not when it triggers). An invalid value (or an invalid matching override) makes pi error rather than fall back to a default; the countdown mirror is more lenient and degrades to `?` (see below).

Unusable settings are never hidden, not even by `"near"` — they are the reason the number is missing:

- `!` — `keepRecentTokens` is at or above `window - reserveTokens`, so pi cannot find a cut point at all. The manager warns once with both numbers. Lower `compaction.keepRecentTokens` in pi settings or use a larger window.
- `?` — the countdown's mirror of pi's settings could not resolve a value (a non-integer, negative or non-number setting, or a file that does not parse; `0` is valid here too). pi itself errors on such a value instead of falling back; the mirror just shows `?`, tries the next valid layer for the number, and the warning names the dotted path.

Both markers are one-off diagnostics: with `countdown = false` the statusline stays clean, but the same problems are still reported (once) by the notification.

Auto-compaction itself stays pi's: `:PiToggleAutoCompaction` / `pi.toggle_auto_compaction()` flips the backend's global `compaction.enabled` in `<agent_dir>/settings.json` (default `~/.pi/agent/settings.json`), and the `compaction` icon shows the state — see [Sessions → Compaction](sessions.md#compaction) for the global-vs-project and running-session caveats. With no active session the command is a silent no-op.

pi checks the threshold at three moments: before a new prompt is sent, between tool turns inside a run (`prepareNextTurn`, as soon as the threshold is reached), and after a run ends. `󰏗 now` therefore means "already at or past the threshold; the next check will compact" — it does not interrupt the current turn on the spot.

## Compaction timeline (`:PiCompactions`)

`:PiCompactions` opens a read-only timeline of every compaction this session ran, newest first. It is the after-the-fact view the chat block cannot give you: one row per compaction, with the numbers pi reported and the actions that make them useful.

```
#3  14:32  threshold  150k → 32k  12s  $0.003  12/4 files  "Auth refactor…"  󰏗pi2
#2  13:05  manual      98k → 28k   8s  $0.002   9/2 files  "Focus on tests"
#1  11:20  overflow   210k → 40k  21s  $0.006  20/6 files  "Recovered from 400"
```

- `#N` / `14:32` — the compaction's ordinal in the session and its local time.
- `reason` — `manual` (`:PiCompact`), `threshold` (pi's auto-compaction) or `overflow` (a provider context-overflow error; a stopped turn whose `input + cacheRead` exceeds the window; or a recoverable `stopReason: "length"` truncation, which pi retries once on the same model after compacting).
- `before → after` — the occupancy pi reported and its heuristic estimate of the rebuilt context. A resumed session whose entry predates the estimate shows `?`.
- duration, summary cost and `read/modified` file counts — only the parts pi reported.
- the summary's first line, flattened and elided; the trailing `󰏗pi2` marks a summary produced by the bundled pi2-compaction checkpoint layer.
- `aborted` / `failed` for a cancelled or failed compaction, in the warning colour.

Keys (buffer-local, list only):

| Key | Action |
| --- | --- |
| `<CR>` | Jump to this compaction's block in the chat history |
| `gp` | Show the full summary in a float |
| `d` | Diff this summary against the previous compaction (unified) |
| `y` | Copy the summary to the clipboard |
| `r` | Request a new compaction with this one's focus instructions |
| `q` | Close the panel |
| `?` | Toggle a help overlay listing these keys |

Rows come from the live RPC events (`compaction_end` carries the reason, both token counts, the usage and the file lists). For a resumed session the panel also reads the persisted compaction entries once per session file, so the timeline is complete without replaying the conversation; without a session or before the first compaction it keeps the bare `Compactions` title (nothing to count) and shows the `no compactions` placeholder instead of an error.

The panel renders the shared side-panel container (`lua/pi/ui/panel_header.lua`, the same container as `:PiTodo` and `:PiTasks`): a blank spacer, the dimmed [`PiPanelTitle`](highlight-groups.md#side-panels) title line (`󰏗 Compactions · 3`), a dimmed `? help · q close` hint, a blank spacer, then one row per compaction with the same 2-space indent.

The panel is a float by default; `compaction.panel.mode = "side"` puts it in the tab's right column (the same geometry plumbing as `:PiTasks`), and `compaction.panel.width` / `height` size it.

## Navigation

Moving between π panels and scrolling the history without leaving the prompt are some of the most common things you do during a session, so they're worth setting up properly. As with the rest of [Keymaps](keymaps.md), pi2.nvim doesn't bind these by default — it just exposes the API and lets you wire it into the navigation conventions you already use.

### Focus

Three functions move focus between the panels of the current chat:

```lua
local pi = require("pi")

pi.focus_chat_history()      -- jump to the history window
pi.focus_chat_prompt()       -- jump to the prompt window
pi.focus_chat_attachments()  -- jump to the attachments window
```

All three are no-ops when no π session is active in the current tab.

The natural place to bind them is inside the panel buffers themselves, via `FileType` autocmds on `pi-chat-history`, `pi-chat-prompt`, and `pi-chat-attachments`. The example in [Keymaps](keymaps.md) wires `<S-Up>` / `<S-Down>` to walk between panels, but the actual keys are entirely up to you — use whatever you already use for window navigation in the rest of Neovim.

### Scrolling history from the prompt

When the agent is in the middle of a long answer, you usually want to keep typing your next message _while_ peeking at what just scrolled past. Leaving the prompt to scroll the history is awkward, so π lets you scroll the history window from anywhere:

```lua
pi.scroll_chat_history("up")     -- scroll up by 15 lines (default)
pi.scroll_chat_history("down")   -- scroll down by 15 lines
pi.scroll_chat_history("up", 2)  -- finer-grained scroll, 2 lines at a time
```

The second argument is the line count; it defaults to `15` when omitted. Bind both a coarse and a fine-grained step if you want — a fast jump for skimming and a slow nudge for reading.

There are also jump-style helpers:

```lua
pi.scroll_chat_history_to_bottom()                 -- jump to the very latest line
pi.scroll_chat_history_to_first_agent_response()   -- jump to the first agent response in the latest user turn
pi.scroll_chat_history_to_last_agent_response()    -- jump to the last agent response in the latest user turn
```

The agent-response jumps are particularly handy when the agent produced multiple text blocks for one prompt: use the first jump to start reading that turn, or the last jump to revisit the newest block.

**Auto-follow.** While new content streams in, the history window follows the bottom as long as your cursor is parked there. The moment you move the cursor away — any movement in the history window, or `pi.scroll_chat_history("up")` from the prompt — following stops: streaming keeps appending but never moves your cursor or scroll position again. Following re-attaches when you return to the very bottom (`G`, scrolling back down, or `pi.scroll_chat_history_to_bottom()`). The agent-response jumps also detach, so you can read a past block in peace while the agent keeps working.

Like the focus functions, all scroll functions are no-ops when no session is active. See the [Keymaps](keymaps.md) example for typical bindings inside the prompt buffer.

### Turn navigation

Scrolling is line-oriented; reading a conversation is turn-oriented. Two motions jump the history window from one user message to the next or the previous one, without leaving the prompt and without touching your text:

| Key | Action |
| --- | --- |
| `]]` | Next turn — the following user message |
| `[[` | Previous turn |

Both are bound **buffer-locally** on the history buffer *and* on the prompt buffer (normal mode, so `Esc` `]]` from where you type), because the motion moves the *history* window's cursor and viewport while focus stays where it is: you do not have to leave the prompt to re-read an earlier turn. They are ordinary Vim motions here, so a count works — `3]]` skips three turns.

Running out of turns is not a dead end: `]]` past the last turn lands on the very latest line and **re-attaches auto-follow** (see below), which is what you want when you finish reading and rejoin the live output. `[[` at the first turn is a no-op.

The same motion is available from Lua, for your own bindings — `<M-]>` / `<M-[>` work from insert mode, where `[[` is a literal bracket:

```lua
pi.goto_turn("next")      -- forward one turn
pi.goto_turn("prev", 2)  -- back two turns
```

Like the scroll helpers, both are no-ops returning `false` when no session is active or nothing has been rendered yet. A turn jump detaches auto-follow exactly like a scroll, so streaming never yanks you out of an older turn; and every jump records the previous position on the jumplist, so `<C-o>` walks back through turn jumps the way it does through any other jump.

### Open file under cursor

Tool blocks print the paths they touch, and agent prose often references files. π can open the file on the history line under the cursor — in a **new tab** of its own, so looking at code never takes width away from the agent column:

```lua
pi.goto_file_under_cursor() -- returns true when a file was opened
```

It recognizes a bare path (the tool body lines contain the path — shortened as described in [Path display](#path-display)), an `@path` mention with an optional `#L<line>`, a `path:line` suffix, and the full-output temp path in a bash truncation notice (`Output truncated. Full output: /tmp/…`), and jumps to the indicated line when present. Inside a tool block the real path comes from the tool call's own arguments, so it resolves even when the rendered line shows only a file name; relative paths are resolved against the session cwd first and then against Neovim's cwd. Lines that don't resolve to a real file are ignored. In a collapsed grouped run, a pinned file row also carries its real path (even when the ledger shows only the shortened tail), so `gf` opens it; the directory header, the `⋯ +N more files` cap row and failure rows are not files and do nothing. When the tab already has a real code window beside the chat — the split layout, `layout.side.full_tab = "never"`, or a tab where a file was already open — that window is reused; `winfixbuf`-pinned windows (π panels, the sessions list, anything you or another plugin pinned) are skipped, and otherwise the file opens in a new tab.

`gf` is bound to this on the history buffer by default, so once you move into the history (e.g. `<C-g>h`) you can just `gf` on a path to jump to it. The file tab is a normal tab: edit in it if you like, `:q` closes it, and `gt` / `gT` go back to the agent's tab, which keeps running while you were away.

## Quickfix

When the `grep` tool finishes, its matches are parsed (`path:line[:col]: text`) and loaded into the quickfix list, so you can jump between them with `:cnext` / `:cprev`. The `find` tool's file list can be loaded the same way (disabled by default; `glob` is accepted as an alias for older pi versions that named the tool `glob`). Reported paths are relative to the **session's workspace**, so they are resolved against the session cwd — a [worktree session](worktrees.md#what-a-worktree-session-is) (or a session resumed from another directory) loads entries for the files it actually searched, not for a same-named file in your own cwd.

The quickfix window is **never opened automatically** — use `:copen` to see it. Each list is titled `pi <tool>: <pattern>` (or `pi <tool>` when there is no pattern). Errors are never loaded, and an empty match list leaves your current quickfix state untouched. Ownership follows **emission order globally**: there is one Neovim quickfix list and the emission sequence is shared across sessions and tabs, so an earlier-emitted search call that finishes late (even one emitted in another tab) does not overwrite a later-emitted call's list.

```lua
require("pi").setup({
    quickfix = {
        grep = true,  -- grep matches (default on)
        find = false, -- find file list
        glob = false, -- alias of `find` for older pi versions
    },
})
```

## Grouped assistant rendering

By default π² draws a turn **quietly**: the assistant is labelled once, and a stretch of thinking and tool calls between two answers is folded into one row you can open. The option is `assistant_render` (`"grouped"` by default); `"classic"` brings back the flat waterfall, one label per assistant message and every thinking block and tool call on its own rows.

A long stretch of tool calls therefore collapses into one giant group. The bundled progress-update extension keeps the model oriented during it: its system guideline asks for a one-sentence progress update at natural phase boundaries, and when 5 tool calls pass, or 120 seconds pass with at least 2 tool calls, without user-visible assistant text it injects a transient reminder at the tail of the request (at most 3 consecutive times, never persisted, not shown in the chat). Because prose ends the current run, those visible updates land between groups instead of inside one. There is no config option for it — the thresholds are fixed. See [Extensions → Bundled progress-update extension](extensions.md#bundled-progress-update-extension-extensionsprogress-updatests).

```
 󰚩 Jul 24, 21:41

▸ 2 bash, edit · 1 thought · 4s · 1 failed
   󰆍 bash  bun test tests/auth_spec.lua — rejects an expired token
  󰏫 edit  src/auth.ts  +4 -2

Both tests pass now. The middleware rejects expired refresh tokens with a 401.
```

### The summary row

A **run** is a maximal stretch of consecutive thinking blocks and tool calls — prose ends one, and so do `ask`, `todo_write`, a direct `!` command and the turn itself. A run spans assistant-message boundaries within a turn: consecutive assistant messages carrying only thinking and tool calls merge into one run, and a resumed or replayed session groups them exactly like a live one. In grouped mode parallel tool calls of one assistant message join that one run in emission order (one summary row, each call its own member block), and an end event for an unknown `toolCallId` (its start was never seen) joins the open run — or opens a new run after prose or a sealed run — counts in the summary and expands to its block with output instead of leaving a standalone ghost row (`ask` / `todo_write` stay standalone). Its summary row is built from the parts that have something to say, in this order:

- The tool breakdown, in first-appearance order with repeats counted: `2 reads, grep`, `2 bash, edit`. Plural forms are `reads`, `writes`, `edits`, `greps`, `finds`, `ls` and `bash`; a tool without one keeps its own name (`2 codemode`).
- The thought count: `1 thought`, `2 thoughts`. It counts what the model did even with `show_thinking = false`, which only hides the headers.
- The run's wall time, from its first member to its last finished tool: `320ms`, `1.2s`. This is the machinery's clock, not the turn duration on the completion marker. Live, it measures monotonic wall time; on a resumed or replayed session it is derived from the session's recorded timestamps (first assistant message start to the last finished tool or assistant message end) instead of the replay clock. A legacy record with no timing data omits the duration entirely, while an aborted run shows an explicit `aborted` in the duration's place and no duration (deterministic rendering: `N failed`, pinned failure rows and emission order, no `…ms`), and a sub-millisecond span is never printed as `0ms`. Expanded member tool blocks still show their own `Took …` from recorded `durationMs`.
- `N failed` — only when something in the run failed.

The summary row itself is the fold glyph plus those parts (`▸ 2 bash, edit · 1 thought · 4s`); it carries no thinking icon. `N steps` appears only as a last-resort fallback when both the breakdown and the thought count are empty. While the run is **open** — the current turn's assistant has not sealed it — an animated spinner is drawn inline right after the fold glyph, and a **live activity row** is drawn just below it (virtual lines on it, display only):

```
▸ ⠋ 2 bash, find, dispatch_subagents
  󰆍 bash  git status --short --branch · 1.4s
  󰟶 thinking…
```

- One row per executing tool call, oldest first, each after a two-space indent with the tool's own icon, its display name and a one-line detail of the call's core parameters (its query, url, claim, pattern, task label or message summary — the RPC tool name is never changed, optional flags such as timeouts are not added, and `read`/`edit`/`write` paths are workspace-relative). The activity rows carry no spinner, so each icon lines up with a pinned row's icon. Past three concurrent calls the rest collapse into ` (+N)` on the last tool row; while a thought is streaming it always keeps the last row, so at most two tool rows show and ` (+N)` counts only the hidden tools.
- The streaming thought gets its own row, always the last one, after the calls, with the thinking icon (`labels.thinking`) and a rolling tail of the text being generated — or `thinking…` before any text arrives.
- With the run open but nothing executing — waiting for the model — the row reads `  working…`.
- The spinner sits inline on the summary row after its fold glyph (`▸ ⠋ 2 bash…`) and advances with the `spinner` preset and its `refresh_rate`, the same timer and frames as the statusline and running tool headers; the activity rows themselves carry no spinner. The run's live elapsed time (` · 1.4s`) is appended to the first activity row, so it ticks up while a long call runs; while the run is live the summary row itself omits the duration.
- Rows are capped to the window width and shortened with `…` — a tool's detail is middle-elided (head and tail kept, tail-heavy), the thinking preview keeps its tail — so a narrow window truncates where it still reads instead of clipping at the edge. The width budget uses `vim.fn.strdisplaywidth` and assumes single-cell glyphs (the default `ambiwidth=single` and a single-width Nerd Font); with `ambiwidth=double` or a double-width icon font a row can be one or more cells wider than the window, and since virtual lines do not wrap its tail (elapsed time / ` (+N)`) may clip.

Sealing the run — the turn ending, a following user message, prose/system/error/compaction content, abort, or a breaker tool — removes the activity row and the summary spinner and restores the static summary (`▸ 2 bash · 1 thought · 8.4s`) with the duration back in its usual place. A replayed or historical session never shows the activity row or a thinking icon on the summary row. Reattaching a live view (for example switching to a sub-session view and back while a run is in flight) rebuilds the chat from the transcript without losing the in-flight run: an unfinished tail run is revived from the replayed transcript, so its spinner, activity row and elapsed clock continue and the call's later end lands on that same run. The activity row is drawn as virtual lines and the spinner as inline virtual text, so the buffer keeps the static summary: copying a message and `:PiCopy` still return the source text, and the turn's undo/`changelist` is untouched.

### Pinned rows

What a reader can act on is never folded away. While the run is collapsed its inner rows are the failures first, then a per-file ledger of the files it changed, then a blank line:

- A failed call keeps one row of its own, in call order: `  <failure-label> <icon> <tool>  <core-parameter detail> — <why>`, with the single ` — ` when there is no detail. The default failure label is `` (`labels.tool_failure` in your config); a leading duplicate failure mark in the reason (`✗`, `✘`, `✕`, `×` or the configured label) is stripped, so a result line `✗ rejects an expired token` renders as `rejects an expired token`. `edit` / `write` details use the workspace-relative path. The reason is the result's first line that looks like a failure (`✗`, `fail`, `error`, `expected`, `received`, `not found`, `no such file`, `denied`) or, if none does, its first line (target 120 display columns); a failed result with no text falls back to its status (`error`, `rejected` or `aborted`). Failure rows are never merged, never capped and never contribute to the ledger: a missing `edit` match or a failing test suite says what went wrong without opening anything and creates no file row. The row is highlighted in segments: failure glyph `PiToolError`, icon/name `PiToolHeader`, gaps and ` — ` `PiToolStatus`, detail and reason `PiToolCall`.
- The ledger has one row per **distinct file** the run changed successfully, in first-appearance order, summing every `edit` and `write` to that file: `<icon> <verbs>  <path>  <stat>`. `verbs` uses the summary's vocabulary (`write, 2 edits`; the icon is the file's last contributing verb), and `stat` sums added and removed lines — a `write` counts its content lines as added, a file that was only written reads `+N lines`, and a file with any `edit` reads `+A -R` (or `+A` when nothing was removed). A failed call, a no-op `edit` and an empty `write` contribute nothing and create no row.
- Paths are workspace-relative; a file under your home but outside the workspace shows as `~/…`, and one outside home stays absolute. When two or more files share a directory, the longest common directory is factored into one header row (`  󰉋 <dir>/`) and the file rows sit one level deeper, showing only the tail (`types.ts`, `descriptors/location.ts`).
- **Every pinned row is one line fitted to the history column** within a display-column budget of `max(20, window-width - 1)` (measured with `strdisplaywidth`, UTF-8 safe): failure rows, the directory header, file rows and the cap row all stay on one buffer row instead of soft-wrapping. A long directory path is middle-elided preserving its trailing `/`; a file row keeps its icon/verbs head and right-hand diffstat intact while middle-eliding the path tail (so the file name stays visible). On a failure row the reason has priority and is middle-elided with a single `…`; the input detail is elided or, at narrow widths (below a 16-column detail share / 30% of the free space), dropped entirely so the reason keeps the row. A window resize (or showing the history in a newly sized window) re-fits collapsed pinned rows automatically without changing `<Tab>`, `gf` or copy state.
- `assistant_files_max` (default `10`) caps the file rows; the rest collapse into one `  ⋯ +N more files` row (also width-fitted). `0` shows every file; failure rows are never capped.
- `gf` on a file row opens that file — the row keeps the real path internally, so shortening or elision cannot break it. On the directory header, the cap row and failure rows `gf` does nothing: they are not files.

When a failed call is expanded inside the run, its block footer shows the same failure reason as a single width-fitted line (`  <reason>`, reason stripped of a duplicate leading failure mark, falling back to `error` / `rejected` / `aborted`) — but only when the block body does not already contain that reason (a rejected `edit` whose body is the diff is the canonical case). When the body already shows the reason, the footer degrades to the classic whole-row status line (`  <status>`), with the whole row in `PiToolError` and no duplicated reason. `assistant_render = "classic"` (and standalone breaker tools such as `ask` / `todo_write`) keep the classic `  <status>` footer. `<Tab>` on any pinned row still expands the run; replay/resume, abort and the live activity row are unchanged. File rows use `PiToolHeader` / `PiToolCall`, and the directory header and cap row use `PiToolStatus` — no new groups.

A run of 20 calls across 8 files collapses to:

```
▸ 8 writes, 12 edits · 614ms
  󰉋 apps/web-antd/src/views/intelligent-qa/utils/qa-tool-renderers/
    󰏫 write, 2 edits  types.ts  +80 -10
    󰏫 write, 3 edits  format.ts  +358 -18
    󰏫 write, 2 edits  phase.ts  +95 -9
    󰏫 write, edit  descriptors/location-view.ts  +250 -5
    󰏫 write, 2 edits  descriptors/location.ts  +161 -9
    󰏫 write, edit  descriptors/index.ts  +3 -2
    󰏫 write, edit  registry.ts  +108 -1
    󰆓 write  index.ts  +3 lines
```

A successful `read`, a passing `bash` and a thought get no row at all: the summary already counts them.

### Expanding a run

`<Tab>` on the summary row — or on any pinned row — expands the run into the original member blocks in emission order: thinking one-liners and tool blocks with their own thresholds (a `bash` block inside an expanded run is still collapsed to its first line by its own threshold, and `<Tab>` on its header toggles that block). `<Tab>` on the summary row collapses it again, restoring the pinned view exactly. Expanded state is snapshotted coherently: live member updates and member `<Tab>` toggles survive collapse → re-expand losslessly, and a late tool/thinking end on a sealed run updates only that run's member rows — never consuming or deleting prose or user content rendered after the run. Runs are also included in [`pi.toggle_history_blocks()`](api.md) (expand/collapse everything at once), and the copy key (`gy`) on a run copies the members' source text, never the summary line.

While a run is collapsed its member rows take no live updates: streaming thinking previews and partial tool output — including concurrent updates from parallel calls — stay hidden, with each member's updates confined to its own member block, and the finished content is there the moment you expand it. What stays live is the spinner on the summary row and the activity row below it, which names the executing calls and carries the rolling thought tail. The summary itself keeps counting — the breakdown and failures, with the duration ticking on the activity row — so a long turn shows one row that ticks rather than a wall of blocks. Collapsing and expanding leave the activity row in place: it always sits below the summary row, so `<Tab>` swaps only the member rows.

### Classic layout

`assistant_render = "classic"` restores the flat waterfall: one label per assistant message, no runs, no pinned rows, every block rendered as described below (there is no summary row and no activity row; each running block keeps its own header spinner). It is the escape hatch for reading a turn's machinery block by block (or for a frontend that diffs the buffer). The option is read at render time, so a switch applies to the content drawn after it; what is already on screen keeps its layout until the history is re-rendered (a resume, a reload, a layout toggle).

## Tool blocks

When the agent invokes a tool, pi2.nvim renders the call inline in the chat history as a **tool block**. Each block shows the tool name, its input summary, and its output. Blocks use a fold indicator (`▾`/`▸`) and indentation instead of box-drawing borders — chrome stays out of the way. In the default [grouped layout](#grouped-assistant-rendering) a call is usually a member of a run until you expand it; everything below describes the block itself, which is what you see expanded, and what you always see with `assistant_render = "classic"`.

Tool calls of one assistant message run concurrently by default and render as their own blocks in **emission order** — in the grouped layout they are members of one run (see [Grouped assistant rendering](#grouped-assistant-rendering)) — completion never reorders rows, each running call has its own spinner, and output, duration and footer stay inside the call's own block. The real-backend proof is `make e2e-parallel-tools`, covering plain two-call overlap and interleaved streaming from both calls. See [Interface → Tool blocks](ui.md#tool-blocks) and [Troubleshooting → Concurrent tool calls](troubleshooting.md#concurrent-tool-calls).

```
▾ 󰻂 bash
  rg -n 'foo' lua/

  …12 lines
  lua/pi/init.lua:42: foo = 1
```

Successful tool calls end silently (a blank breathing line); only errors print a footer. In classic mode (and for standalone breaker tools such as `ask` / `todo_write`) that footer is the status line `  <status>`; a failed member expanded inside a grouped run instead carries its failure reason (`  <reason>`, the same width-fitted reason as its pinned row, falling back to the status when there is no text). The labels come from `labels.tool`, `labels.tool_failure` in your config (the default failure label is ``). A spinner animates on the header row while the tool is running. On pi 1.1.0 and newer, a completed tool also shows how long it ran next to its status — `Took 1.2s`, or `Took 234ms` below one second; older pi versions (and legacy session records) carry no duration field and render exactly as before.

### Inline vs full blocks

Tools come in two rendering styles:

- **Inline tools** render as a single line. `read` is the canonical example — it shows `read tools.lua (42 lines)` and stays on one line even when the file is huge, because inlining the content would just be noise. Consecutive inline tool calls are grouped without blank lines between them.
- **Full-block tools** get the multi-line indented block shown above. `bash`, `wait_task`, `stop_task`, `list_tasks`, `edit`, `write`, the built-in read-only search tools (`grep`, `find`, `ls`), the four [pi-web-access](https://github.com/nicobailon/pi-web-access) tools (`web_search`, `fetch_content`, `source_check`, `get_search_content`), [`codemode`](#code-mode-codemode), and any tool pi2.nvim doesn't have a dedicated renderer for fall into this category.

### Terminal colours (ANSI)

Tool output often carries terminal control sequences — `ls --color`, `git status --color`, `grep --color`, pytest and cargo report their results in colour. The pi backend hands pi2.nvim that text verbatim, so pi2.nvim renders it: **SGR colour codes become real highlights in the tool block**, using the active colorscheme where it has a matching semantic hue (an ANSI red borrows `DiagnosticError`'s foreground, green `DiagnosticOk`, yellow `DiagnosticWarn`, and so on) and the xterm palette otherwise. 16-colour, 256-colour and 24-bit (`38;2;r;g;b`) values all work, as do bold, dim, italic, underline, strikethrough and reverse video.

The escape bytes themselves never reach the buffer. They would otherwise show up as caret notation (`^[[1;32m`) and count as two display columns each, breaking every width computation — copy, search, `gf`, and the collapse thresholds above all see only the visible text. Colours survive `<Tab>`: a collapsed block re-colours the output tail it duplicates.

Two limits are deliberate:

- **Non-colour sequences are dropped, not emulated.** Cursor movement, line erases and OSC titles from progress bars leave nothing behind, so a `\r`-animated progress bar reads as its last rendered line rather than replaying the animation. A true terminal emulator would be needed for that; a chat log is not one.
- **A `!` block normally has no colours to show.** The backend already strips ANSI from direct bash output before streaming it (`bash_executor` sanitises each chunk), so `!ls --color` is plain text while the same command run by the *agent* through the `bash` tool keeps its colours. pi2.nvim still runs `!` stream and final output through the same SGR scan/apply path defensively, so any surviving SGR sequence renders like tool output (output-like codemode section rows go through the same path).

Colouring is automatic and self-disabling: pi2.nvim has no option for it. If creating a highlight group or extmark ever fails (an old Neovim, a torn-down buffer), the renderer turns itself off for the rest of the session and tool blocks keep rendering the escape-free text. Only terminal/tool output is colourised with `PiAnsi`; every other display surface — tool input (bash command / codemode script), assistant prose and streamed text, user messages, thinking blocks and previews, error/system/startup messages, compaction summaries, pending queue and vision previews, bash status/error lines, session replay (including the sub-session viewer), and non-history panels (tasks list/preview/output, sessions picker rows/groups, ask dialog, `dialog.info`/`select`, todo panel) — is escape-sanitized, so raw control bytes never reach the buffer. An escape sequence split across streamed deltas is reassembled before stripping. The writable proposed-diff buffer (`ui/diff.lua`) is deliberately not sanitized, because it is file content that gets written back to disk.

### Path display

Models usually refer to files by absolute path (`/home/you/proj/apps/web/src/Foo.vue`). The workspace prefix is implied by the session, so tool blocks strip it:

- `read` shows the **file name only** — `read tools.lua (42 lines)`. It is the highest-frequency path in the history, and the line count carries the rest of the signal.
- `edit` and `write` show the path **relative to the session cwd** — `lua/pi/ui/chat/tools.lua`. A path outside the workspace falls back to `~/…`, and one outside your home directory stays absolute.
- `grep`, `find` and `ls` treat their `path` argument the same way — `/TODO/ in lua/pi`, not `/TODO/ in /home/you/proj/lua/pi`. Two rules make that safe: an argument already relative (`.` most of the time) is printed **verbatim**, since it has no prefix to strip, and an absolute path pointing at the workspace root itself collapses back to `.` rather than to the home form `~/proj`.

This is display-only. `gf` / [`pi.goto_file_under_cursor()`](#open-file-under-cursor) resolves the real path from the **tool call's arguments**, not from the rendered text, so a shortened (or file-name-only) line still opens the right file. The shortening covers those arguments only: what a tool *prints* — a `find`/`ls` file list, the `path:line: text` rows of a `grep` — is rendered as the tool emitted it (which is workspace-relative in practice, and is what [quickfix loading](#quickfix) resolves against the session cwd). Placeholders are the one other thing dropped from an argument — see below.

### Optional arguments a model stringified

A block body echoes the call's arguments, so a placeholder that is not really an argument would read as one. `null` and `undefined` are dropped wherever the argument is **optional** — a needle, a search path or glob, a `get_search_content` selector — so `wait_task` on a task with no needle reads `npm run dev · b3f2a1 (timeout 30s)`, never `… · until "null"`, and `grep` with `"path": "null"` reads `/foo/ in .` instead of `/foo/ in null`. A JSON `null` was never rendered (it arrives as a non-string and fails the type check), but models routinely *stringify* an optional argument they mean to omit, and such a row is noise the reader cannot act on. A `wait_task` whose needle was just such a placeholder also does not carry the `pattern not seen` badge, because that badge would point at a needle the block no longer shows; the result text still quotes what the wait was watching, so the outcome stays readable.

Only those two words are treated this way, trimmed and case-insensitively: `none`, `nil` and `-` are ordinary values a path, a glob or a needle may really carry. Nor does the rule touch an argument whose value *is* the content — `command`, `pattern`, `claim`, `data` are always printed as given, so a `grep` for the word itself still reads `/null/ in .`.

### Auto-collapse and `<Tab>`

Every full-block tool has two collapse thresholds:

- `input_visible` — how many lines of the input/arguments to show when collapsed. Extra lines become `+N lines`.
- `output_visible` — how many lines of the tool output to show when collapsed. The remaining output becomes `…N lines`.

When a tool's input or output exceeds its threshold, the block is auto-collapsed on first render (the fold indicator changes from `▾` to `▸`). You can toggle between the collapsed and fully-expanded view with `<Tab>` while the cursor is on the block in the history buffer. The same `<Tab>` also toggles a [grouped run](#grouped-assistant-rendering), the [startup block](#startup-block) and [thinking blocks](#thinking) when the cursor is on one of those instead — pi2.nvim dispatches based on what you're hovering over. In the prompt buffer `<Tab>` is not this toggle: it cycles the current model's thinking level (see [Prompt](#prompt)).

A few renderers opt out with `always_expanded`. It bypasses the auto-collapse path entirely — window-width elision included — so the block header carries a plain two-space indent instead of a `▾` fold glyph and `<Tab>` has nothing to toggle on it. `edit` and `write` use it because the rendered diff is the content you came to read (a collapsed block used to replace exactly that diff with a `…N lines` marker), and `todo_write` uses it so the checklist is always whole. `dispatch_subagents` simply declares no thresholds, so it never folds by line count but is still elided when a line is too wide for the window, and `<Tab>` expands it back.

A collapsed line that is still wider than the window is elided in the **middle** (`apps/web-antd/src/views…/ReportMetricsFormDrawer.vue`) rather than cut off at the right edge, so the file name of a path — or the end of a command — stays readable. Expanding the block (`<Tab>`) always shows the full line.

A collapsed block puts the `+N lines` input marker **below** the visible input line(s) rather than above them, so the first line of the block is the first line of the call — the script, the command, the pattern — and only the elision marker follows. A collapsed block also auto-closes an unbalanced markdown fence: when the visible output contains ```` ``` ````, a closing fence is appended for the collapsed render, so tool output can never bleed code styling into the rest of the conversation. When the visible tail carries [terminal colours](#terminal-colours-ansi), the collapsed line keeps them.

Bind `pi.toggle_history_blocks()` to expand/collapse all expandable history blocks at once — grouped runs included; the [Keymaps](keymaps.md) example uses `<C-o>`.

Built-in thresholds:

| Tool | `input_visible` | `output_visible` | Notes |
| --- | --- | --- | --- |
| `bash` | 1 | 1 | Shows first line of command + first line of output when collapsed |
| `wait_task` | 1 | 6 | Background-task wait — the task's command, its id and the attach window are the input; the waited task's output is the body, which is the only place a backgrounded command's output reaches the chat |
| `stop_task` | 1 | 6 | Background-task stop — the task's command, its id and the SIGTERM grace window; the result body leads with what the process was signalled with, then its output |
| `list_tasks` | 1 | 12 | Background-task list — one body row per task (`command · id · state · elapsed`), named the way `wait_task` names one; each row's own state already says whether a finished task is included, and the rows are not the extension's id-first text |
| `task_input` | 2 | 6 | Background-task stdin — the task it targets (command · id) and the line written to it are the input; the task's answer is the body |
| `read` | — | — | Always inline |
| `edit` | — | — | Always expanded (`always_expanded`) — the rendered diff is the content, so it is never collapsed or width-elided |
| `write` | — | — | Same shape as `edit` for a whole-file write |
| `grep` | 1 | 1 | Built-in search — `/{pattern}/ in {path}`, with optional `({glob})` and `limit {limit}` |
| `find` | 1 | 1 | Built-in search — `{pattern} in {path}`, with optional `(limit {limit})` (`glob` is accepted as an alias) |
| `ls` | 1 | 1 | Built-in listing — `{path}` (defaults to `.`), with optional `(limit {limit})` |
| `codemode` | 1 | 3 | Code-mode tool — the JavaScript script is the input; nested tool calls plus numbered output sections are the output |
| `web_search` | 1 | 1 | [pi-web-access](https://github.com/nicobailon/pi-web-access) — the `query`, or up to three `queries` joined with ` · ` (longer lists truncate as `…(+N)`) |
| `fetch_content` | 1 | 1 | pi-web-access — the `url`, or each entry of `urls` on its own line |
| `source_check` | 1 | 1 | pi-web-access — the `claim` being checked |
| `get_search_content` | 1 | 1 | pi-web-access — a readable selector wins: `query` replaces `queryIndex`, `url` replaces `urlIndex`, and either hides `responseId`; only with neither `query` nor `url` does the input show `responseId` plus the index selectors (`responseId · urlIndex 1`) |
| `dispatch_subagents` | unlimited | unlimited | Sub-agent fan-out — the body is one status line per item (`  ├─ ✓ name`, `  └─ ✗ name — error`; see [Extensions → Bundled sub-agent extension](extensions.md#bundled-sub-agent-extension-extensionssubagentts)), so the block never auto-collapses (only window-width overflow truncates) |
| `list_subagents` | — | — | Always inline |
| `read_subagent` | — | — | Always inline |
| `list_batches` | — | — | Always inline |
| `poll_subagents` | — | — | Always inline — the batch is named by its item labels (`auth-review, schema-fix, docs-sweep, +2`, from the persisted batch record) rather than its id, and the header status adds the failed/cancelled items (`5/5 partial · ✗ schema-fix, ✗ docs-sweep`) |
| `wait_subagents` | — | — | Always inline — same row as `poll_subagents`, plus the wait window when one was passed (`… (timeout 300s)`) |
| `stop_subagents` | — | — | Always inline |
| `todo_write` | — | unlimited | Session todo checklist — no input line; the full ✓/◐/○ checklist (one row per item; the progress count rides the block header) is always rendered (`always_expanded`, no fold to toggle, no window-width elision either). See [Todo list](#todo-list) |
| (unknown) | 1 | 1 | Default renderer picks the first string argument as summary |

### Status resolution

pi2.nvim picks the tool's display status from the `isError` flag plus any status prefix embedded in the result text by an extension:

| Prefix in result | Display status |
| --- | --- |
| _none_ (and `isError=false`) | `completed` |
| `[accepted]` | `completed` (blocked but the action was applied) |
| `[rejected]` | `rejected` (user or policy refused) |
| `[aborted]` | `aborted` (turn was aborted while the tool was in flight) |
| _none_ (and `isError=true`) | `error` |

The prefix is stripped from the displayed text before the block is rendered, so your users never see the raw `[accepted]` / `[rejected]` markers — just the tool block in the corresponding state. This is how the permission extension in [Diff review](diff-review.md) communicates "accepted but already applied elsewhere" back to pi2.nvim without looking like an error.

### Customization

> [!NOTE]
> Tool renderers are currently **hard-coded** in `lua/pi/ui/chat/tools.lua`. There's no config surface for registering your own renderer or adjusting built-in thresholds. If you'd like any of these to be configurable, please open an issue.

### Code mode (`codemode`)

`codemode` is a pi tool whose input is raw JavaScript, run in a QuickJS sandbox where the script can call other tools and `models` itself — only what the script prints reaches the model. pi2.nvim renders it as a full block:

```
▾ 󰌞 codemode                        1 call · 2 outputs   Took 0.5s
  const r = await tools.mcp__trilium__search_notes({ query: "note.type = text" });
  ↳ ✓ mcp__trilium__search_notes {"query":"note.type = text","limit":3…  418ms
  ── text 1/2 ──
  isError=false blocks=1
  ── text 2/2 ──
  {"totalResults":1288,…
```

The script is the block input, syntax-highlighted as JavaScript when the treesitter `javascript` parser is installed (the same highlighting now applies to `bash` input). Under `render = { engine = "render-markdown" }` it is a fenced `javascript` code block instead.

pi's wire boilerplate is dropped: the `Script completed` / `Script failed` line, `Wall time … seconds`, and `Output:` never reach the buffer, because the block header already carries the status and `Took …`.

Nested tool calls render before the output, one row each — `↳ ✓ mcp__trilium__search_notes {"query":"note.type = text"} 418ms`. The glyph vocabulary is the one shared with the [sub-agent tree](extensions.md#bundled-sub-agent-extension-extensionssubagentts) (`◐` running, `✓` ok, `✗` error, `⊘` cancelled), arguments are cut at 40 characters, a duration is appended as `418ms` or `1.2s`, and a call that reports a cost gets a `$0.0012` tail. A failing call adds one indented continuation row with the first line of its error, and past 50 calls the tail collapses to a `… N more calls` row. While the script runs, the block lists the calls it has made so far — the most recent eight, prefixed with `… N earlier calls` once there are more — and replaces them with the final rows when it finishes.

Output is split into sections with headers instead of pi's raw `==> text N/M <==` markers, and surviving non-empty text items are renumbered contiguously: markers whose items are empty or whitespace-only are dropped, so `── text 1/K ──` … `── text K/K ──` has no gaps, and a lone surviving item (`K == 1`) stays unnumbered like pi's single-output rule. A leading unmarked preamble such as pi's `Warning: truncated output…` stays unlabeled and is not counted as an output (an unmarked whole-body output with no markers still counts as one), `── console ──` holds `console.*` output (its `<console_output>` tags are stripped), and `── error ──` carries a failed script's message plus its `Tool calls made before the failure …` line, highlighted as an error. A literal `null` output is a normal numbered section because pi's wire genuinely emits it. When pi spills a truncated output to a file, a closing `Full output: <path>` row points at it.

The block header carries a badge with the call and item counts — `▾ 󰌞 codemode  1 call · 2 outputs  Took 0.5s` — and omits the part that would say nothing (no calls, or a single output next to no calls). The `N outputs` count is derived from the final rendered sections — numbered text sections plus `── console ──` when present (or an unmarked whole-body output) — so the badge always agrees with the labels. Collapsed, the block shows the script's first line and the last three output lines, with the usual [`+N lines` / `…N lines`](#auto-collapse-and-tab) markers; `<Tab>` expands it to the full script, every call row, and every output section.

No highlight groups were added for this renderer: the block reuses `PiToolCall`, `PiToolOutput`, `PiToolStatus`, `PiToolError`, and `PiToolRunning`.

## Todo list

For multi-step work the agent can maintain a session todo list with the `todo_write` tool. pi2.nvim injects the bundled [`extensions/todo.ts`](extensions.md#bundled-todo-extension-extensionstodots) extension into every RPC process while `todo.enabled` is on (default) — parent and sub-session children alike.

The tool has **full-replacement semantics**: every call submits the complete list, an empty array clears it, and items are identified by their content — there are no ids that can drift out of sync. Validation is strict and self-correcting: at most one item may be `in_progress` at a time, every item needs a non-empty imperative `content` ("Run the test suite") plus an optional present-continuous `activeForm` ("Running the test suite", shown while the item is in progress), and the list is capped at `todo.max_items` items (default 20). A rejected call returns an error stating exactly what to fix, and the previous list stays unchanged.

The agent is kept aware of an unfinished list across turns: a byte-constant discipline note is appended to the system prompt, and before every LLM call — only while the list is non-empty — a compact status line (`[todo] 2/5 completed — in progress: Running the test suite` plus the incomplete items) is injected non-destructively, meaning it never reaches the session file and is re-computed after compaction. After `todo.remind_after_turns` turns (default 3; `0` disables) without a `todo_write` call, the injection gains a stale-list reminder. The list also survives branch switches and compaction (reconstructed from tool results, with a checkpoint fallback). A **new conversation starts with an empty list**: `/new` (`:PiNewSession`, a bare `/new` in the prompt) resets it, so the fresh conversation is never told about the previous one's unfinished items, and jumping to a `:PiTree` branch that never wrote todos clears the list instead of inheriting one.

### Chat rendering

Each `todo_write` call renders as a [tool block](#tool-blocks) with a checklist icon and a localized label (`todo·write`, zh locale `待办·写` — resolved from `title.lang` / your UI locale like the sub-agent labels). The progress count (`2/5 completed` / `2/5 已完成`) rides the block header as inline status virtual text; the body is the checklist itself:

```
▾ todo·write  2/5 completed
  ✓ Fix the failing spec
  ◐ Run the test suite
  ○ Update the changelog
```

`✓` marks completed items, `◐` the single in-progress item (shown as its `activeForm` when provided, else its content), and `○` pending items. The block never folds — no collapsed state, no `…N lines` elision summary, nothing for `<Tab>` to toggle (see [Auto-collapse and `<Tab>`](#auto-collapse-and-tab)) — so every item is rendered however long the list gets, and an over-long row soft-wraps because the history window has `wrap = true`. `todo.max_items` caps only what the extension accepts when the model submits a list, never what the block shows. Validation errors and empty-list writes fall back to the extension's fixed reply text (e.g. `Todo list cleared`) instead of the checklist. The `:PiTodo` panel and the sub-session viewer still show the progress row in their own rendering (see below).

### The `:PiTodo` panel

`:PiTodo` toggles a read-only side panel with the viewed session's current list — the same three-state checklist, mirrored live from every `todo_write` result, including replayed history. The mirror is keyed by tool call and owned by the latest-emitted `todo_write`: when several overlap in one turn, an earlier call finishing late does not overwrite a later-emitted call's list.

The panel renders the shared side-panel container (`lua/pi/ui/panel_header.lua`, the same container as `:PiTasks` and `:PiCompactions`): a blank spacer, a dimmed [`PiPanelTitle`](highlight-groups.md#side-panels) title line carrying the checklist icon and the progress count (`󰝖 Todo · 2/5 completed`), a blank spacer, then the checklist rows with the same 2-space indent. An empty list keeps the bare `Todo` title and renders the panel's **empty state** under it instead of dropping the header, and the panel's scratch buffer uses the dedicated `pi-todo` filetype (the [sessions overview](sessions.md#sessions-overview-pisessions) keeps `pi-sessions`).

The empty state is a small block rather than a single `no todos` line: a headline in the panel's own text colour, one dimmer line under it, and the panel's one key (`q close`) after a blank line. It is centred on the panel's width; in a panel too narrow to hold the whole block the detail line is dropped before the key, and the headline is truncated with an ellipsis as the last resort — the panel never wraps. The wording says **why** the list is empty, which the panel already knows:

| Reason | Headline | Second line |
| --- | --- | --- |
| the tab hosts no session | `no session in this tab` | `open one from :PiSessions` |
| the session never wrote a list | `nothing planned yet` | `ask, and I'll track it` |
| the list was cleared | `the list was cleared` | the last list's progress (`5/5 completed`), in `PiTodoDone` when every item had been finished |

The copy follows the checklist's language — English, or Chinese when the locale or `title.lang` says so (`清单已经清空了` / `5/5 已完成`).

The panel lives in the **right column** by default (`todo.panel.position = "right"`), below the `:PiTasks` panel: when several panels pick the same column they stack inside it (stacking order sessions → tasks → todo) and the column divides its height by each panel's configured share. `todo.panel.height < 1` is the panel's fraction of its column (default `0.5` — an even split), while `todo.panel.height >= 1` pins a fixed line count; shares are (re)applied whenever a panel opens or closes, and a manual resize persists until the next open/close. Content taller than the panel scrolls. `todo.panel.width` sizes the column when the todo panel is the one that opens it (default `40`). `position = "left"` moves the panel to the left column, and the legacy `"above"` / `"below"` keep stacking it around the `:PiSessions` panel instead of naming a column. `q` closes the panel.

With `todo.panel.hide_when_empty` (default), the panel is hidden while the list is empty; an explicitly opened panel shows its empty state instead. With `todo.panel.auto_open`, the panel opens automatically when the session's todo list becomes non-empty (the first write, or a re-added list after a clear). With `todo.panel.open_with_chat`, the panel opens together with the chat instead — on screen the moment the session opens, and again after a layout switch or a `:PiToggleChat` re-show — and it behaves like a manually opened panel from then on: the empty state stays instead of the panel vanishing when the list empties (`hide_when_empty` only governs `auto_open` panels).

The mirror is keyed per session, and a tab's panel shows the session that tab is currently viewing: a tab can host several sessions over time (parent + subagent children), and each keeps its own list. Viewing a child shows the child's todos, and switching back to the parent re-renders the parent's list immediately — no stale child list lingers. A detached subagent's todos are stored the same way, but they never steal the panel or auto-open it: they surface only when you view that child (for example with `:PiTodo` opened there), and an auto-open fires only when the currently viewed session's own list transitions empty→non-empty. Since a split window can only be created in the current tab, an auto-open that fires while the viewed session's tab is in the background is deferred — the panel opens as soon as you enter that tab, and only if the then-viewed session still has todos. Closing a session drops its todo state. Replacing a tab's conversation does too: `/new`, or loading another session file into the tab (`:PiResume` into the current tab, `:PiFork`, `:PiClone`), drops the previous conversation's list before the panel re-renders — an auto-opened panel closes while `hide_when_empty` is on, an explicitly opened one falls back to the empty state. A loaded conversation then rebuilds its own list from the replayed `todo_write` results.

### In the sub-session viewer

The read-only float viewer (`p` on a row in the [sessions overview](sessions.md#sessions-overview-pisessions), or `:PiSubView`) surfaces the *viewed* session's todos as well, gated by `subagent.viewer.todo` (`enabled`, `auto_open`, `position`, `height`, `max_items` — see [Configuration](configuration.md)). While the list is non-empty, the viewer's footer statusline gains a summary chunk after the context / model / thinking components: `✓ 5/5` once every item is completed, `◐ 2/5` while an item is in progress, `○ 0/5` when nothing has started yet — the same ✓/◐/○ three states as the checklist above, colored with [`PiTodoDone` / `PiTodoInProgress` / `PiTodoPending`](highlight-groups.md#sub-session-viewer). With an empty list, or `subagent.viewer.todo.enabled = false`, the footer stays exactly as it was without the feature — and since the chunk rides in the footer, `subagent.viewer.statusline = false` hides it too. The same replay names a child's background-task blocks with the command they run (`npm run dev · b3f2a1`) instead of a bare task id, and stamps those rows with the child's own session id — so the parent's `:PiTasks` view is unchanged and they appear only under the `A` all-sessions view.

`T` inside the viewer toggles a todo panel anchored to the bottom-right corner of the viewer float (`subagent.viewer.todo.position = "above"` hangs it off the top edge instead, still aligned to the right): the progress header plus the checklist rendered like the `:PiTodo` panel, capped at `subagent.viewer.todo.max_items` items with a `… N more` tail, and sized to its content with an inner padding of one blank line above and below plus one blank column on the left — its height up to `subagent.viewer.todo.height` (a fraction of the viewer height, default `0.35`) and its width at most 60% of the viewer width, longer items clipped rather than wrapped since the panel never wraps. The panel never takes focus — your cursor and current window stay put — and an empty list shows a `no todos` placeholder instead of refusing to open. For a live session, the footer chunk and an open panel both refresh **in place** on every `todo_write` result (the panel repaints and re-fits without moving); a session whose process is gone shows the last list found in its JSONL file as of when the viewer opened, and stays static until you reopen the viewer.

With `subagent.viewer.todo.auto_open`, the panel opens itself when the viewed live session's list transitions from empty to non-empty (the first write while you watch, or a re-added list after a clear — opening the viewer on a session that already has todos does not pop it). Closing the panel with `T` suppresses that auto-open until you press `T` again, and closing the viewer tears the panel down with it (without leaving suppression behind). `enabled = false` drops the footer chunk and makes `T` warn instead of opening the panel.

## Models

π can talk to any model your local pi installation has access to — Claude, GPT, Gemini, Groq, OpenRouter, DeepSeek, locally-hosted models, and whatever else you've configured in your pi backend. pi2.nvim doesn't manage credentials or provider wiring; all of that lives in pi itself. What pi2.nvim _does_ give you is a way to shape the set of models you see, cycle through them quickly, and switch mid-session without restarting the chat.

### The `models` list

The top-level `models` option in `setup()` is an optional **preferred list** of model entries. When set, it curates the subset used by the cycle and select commands below. When unset, pi2.nvim falls back to whatever the backend has available.

It stacks with pi's own model scoping (`--models` CLI flag or `enabledModels` in pi's settings.json, which the backend resolves per session): a configured `models` list wins; otherwise `:PiSelectModel` mirrors the backend scope like cycling already does (see [Cycling and selecting](#cycling-and-selecting)). The two layers are not interchangeable — glob scoping can express provider-wide patterns (`anthropic/*`) or pin thinking levels (`anthropic/*:high`), while `latest = true` below has no glob equivalent — so scope cross-frontend sets in pi's settings, and curate your editor-local shortlist here.

Each entry is one of:

```lua
require("pi").setup({
    models = {
        -- 1. Plain string — exact model ID match (case-sensitive), or a
        --    canonical "provider/modelId" reference to disambiguate IDs
        --    that exist under several providers.
        "gpt-5.3-codex",
        "opencode-go/deepseek-v4-flash",

        -- 2. Exact match (same as the bare string form for IDs that exist
        --    under a single provider; also accepts the "provider/modelId"
        --    form). For an ID duplicated across providers it takes only the
        --    first matching copy.
        { match = "gpt-5.3-codex", exact = true },

        -- 3. Substring match (case-insensitive), all hits included in order.
        { match = "sonnet" },

        -- 4. Substring match with `latest = true` — picks the single model
        --    whose ID sorts last among the matches. Because provider IDs
        --    usually end in a date suffix, this resolves to the newest.
        { match = "opus", latest = true },
        { match = "gpt", latest = true },
    },
})
```

Entries are resolved at each cycle/select call against the backend's current model list. A warning is logged if an entry matches nothing. In the plain-string form, a bare ID that exists under several providers matches every copy (one entry per provider); in the `exact = true` form it takes only the first matching copy. Either way, use the `provider/modelId` form to pin an entry to a specific provider.

### Cycling and selecting

Three commands, each with a Lua API counterpart:

| Command | Lua | What it does |
| --- | --- | --- |
| `:PiCycleModel` | `pi.cycle_model()` | Step to the next model. With `models` configured, cycles within the resolved subset; otherwise uses the backend's own cycle. |
| `:PiSelectModel` | `pi.select_model()` | Open a picker (`vim.ui.select`) to pick a model. Candidates resolve in order: the resolved `models` subset when it has any match → the backend's model scope (`--models` / `enabledModels`, the same set cycling uses) → all available models. An entry list that matches nothing warns and keeps falling through instead of dead-ending the picker. |
| `:PiSelectModelAll` | `pi.select_model_all()` | Open a picker with **all** backend-available models, ignoring both the `models` config and the backend scope. Useful when you want to reach for something you haven't curated into your short list. |

All three take effect immediately and persist for the current session. The active model appears in the `model` statusline component (see [Statusline](#statusline)).

### Per-tab model pinning

The pi backend persists every model switch to its global settings, and fresh conversations resolve their initial model from those settings — so out of the box, picking a model in one tab changes what every *new* conversation starts with, in every other tab too. π pins the model per tab to keep sessions independent: each tab remembers its current model and reapplies it after `:PiNewSession`, so another session's switch never leaks into this tab's next conversation. The pin updates only when *you* switch the model in this tab (via the commands above).

- A brand-new tab still starts from pi's normal resolution (global default / configured model scope).
- A resumed session (`:PiResume` / `:PiContinue`) adopts the model stored in its session file, as resolved by the backend.
- If the pinned model becomes unavailable (auth revoked, model removed), π silently falls back to the backend's choice and adopts it as the new pin.

Typical setup binds the three operations in the prompt buffer: a fast cycle key, a filtered picker, and an "all models" escape hatch. The [Keymaps](keymaps.md) example uses `<M-m>` / `<M-M>` for cycle and select.

## Thinking

Reasoning-capable models (Claude's extended thinking, OpenAI's `o*` family, OpenAI codex, etc.) emit **thinking blocks** alongside their normal output — an internal monologue the model uses to work through a problem before producing a final answer. pi2.nvim renders these inline in the chat history with a distinct `labels.thinking` marker.

### Visibility

Thinking blocks can be noisy, especially on models that think verbosely or on long turns, so you may want to hide them. pi2.nvim shows them by default; you can flip the default and toggle visibility on demand:

- **Default**: `show_thinking` (bool in `setup()`) — `true` by default.
- **Toggle**: `:PiToggleThinking` / `pi.toggle_thinking()` — show or hide all thinking blocks in the current session.

Hiding thinking doesn't change anything on the backend or affect how the agent works; it's purely a view setting.

### Presentation

When visible, each thinking block renders as a **single header line** with an inline preview of the content (truncated to fit the window width). During streaming the preview rolls with the latest text; once finished it freezes to a head summary. A live-measured block under one second shows a bare `Thought` (no fabricated `0s`); `1..59s` shows `Thought for Ns` and a minute or more shows `Thought for Nm NNs`. In classic mode an empty (signature-only) thinking block leaves no header row or blank line behind at all. Press `<Tab>` on the header to expand the full multi-line thinking text, and `<Tab>` again to collapse it back. In the default [grouped layout](#grouped-assistant-rendering) a thinking block is a run member: while its run is collapsed it costs one `· 1 thought` in the summary row and shows no header, and it appears (still one line) when you expand the run. `pi.toggle_history_blocks()` (`<C-o>` in the example keymaps) expands/collapses every expandable block — grouped runs, tool, thinking and startup blocks — at once; blocks that never fold (like `todo_write`, or the always-expanded `edit`/`write`) are skipped.

### Thinking levels

Beyond visibility, reasoning-capable models let you pick _how much_ the model thinks. pi2.nvim exposes the backend's thinking levels:

```
off | minimal | low | medium | high | xhigh | max
```

`off` disables reasoning entirely (where the model supports that), and each successive level gives the model more budget to think. `xhigh` and `max` appear only when the model's `thinkingLevelMap` exposes them; the other five are broadly supported across reasoning models. The currently-active level appears in the `thinking` statusline component as its full lowercase word (`max`, `high`, `minimal`, `off`, …; see [Statusline](#statusline)).

Two ways to change it mid-session:

- **Cycle**: `:PiCycleThinking` / `pi.cycle_thinking_level()` — steps to the next level in the list. Handy for a single key you can tap repeatedly; in the prompt buffer `<Tab>` does this by default in insert and normal mode, configured by `prompt.keys.cycle_thinking` (default `"<Tab>"`, accepts key specs, `false` disables it and leaves insert `<Tab>` to Neovim/your other mappings).
- **Pick**: `:PiSelectThinking` / `pi.select_thinking_level()` — opens a picker (`vim.ui.select`) with the levels the **current model actually supports** (fetched via the RPC `get_available_thinking_levels` command); if the fetch fails it falls back to the full built-in list.

Both operations require an active session with a reasoning-capable model; on a non-reasoning model they warn _"Current model does not support thinking"_ and leave state unchanged.

The default prompt `<Tab>` handles cycling; `:PiSelectThinking` has no default key, so bind it in the prompt buffer if you want the picker on a key (the [Keymaps](keymaps.md) example uses `<M-T>`). When a completion popup is open, its own `<Tab>` still selects candidates; with the menu closed, `<Tab>` cycles the thinking level.

## Markdown rendering

By default the chat history is rendered through [render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim): rendered headings, list bullets, code-block chrome and links. Tool output is fenced so shell content is not misparsed as markdown. If you prefer pi's original **builtin** renderer — treesitter markdown highlights plus custom drawing for tables, message labels and tool blocks — opt out:

```lua
require("pi").setup({
    render = {
        engine = "builtin", -- default: "render-markdown"
    },
})
```

Notes:

- render-markdown.nvim is a dependency of the default renderer; add it to your plugin spec (see [Installation](../README.md#install)). If `engine = "render-markdown"` is active but the plugin is missing, pi warns once and falls back to the builtin renderer.
- pi only appends its `pi-chat-history` filetype to render-markdown's active `file_types`; your existing render-markdown configuration is left untouched.
- render-markdown drives the rendering through its standard event hooks, so it stays in sync as the agent streams. The `markdown`/`markdown_inline` treesitter parsers it needs ship with Neovim ≥ 0.10.

## Buffer reload

When pi's `edit` or `write` tool modifies a file that is currently open in a Neovim buffer, pi2.nvim can automatically reload that buffer so you always see the latest content without a manual `:edit!`.

The behavior is controlled by `reload.mode`:

| Mode | Behavior |
|------|----------|
| `"silent"` (default) | Reload unmodified buffers silently. Buffers with unsaved user changes are left untouched. |
| `"notify"` | Same as silent, plus a `vim.notify` message listing which files were reloaded and which were skipped. |
| `false` | Disabled — buffers are never touched. |

```lua
require("pi").setup({
    reload = {
        mode = "silent",  -- or "notify" or false
    },
})
```

A buffer is considered *modified* when `vim.bo[buf].modified` is true (i.e. the user has unsaved changes). pi2.nvim never overwrites unsaved work — modified buffers are always skipped regardless of mode. Paths are canonicalized (symlinks resolved) before matching, and a relative path is resolved against the **session's workspace** rather than Neovim's cwd, so a [worktree session](worktrees.md) reloads the file it actually edited.

Same-tick calls coalesce: when several `edit`/`write` tools finish in the same event-loop tick, each unique canonicalized path is reloaded once and `"notify"` mode emits at most one reloaded and one skipped notification listing every path.

## Startup block

At the top of every π chat history, pi2.nvim renders a **startup block** — a summary of what the agent has available in the current session. It lives just above the first message and is always in the history buffer.

By default the block starts collapsed (`expand_startup_details = false`): one row, `▸ Loaded resources: …`. Set `expand_startup_details = true` to start expanded (`▾ Loaded resources:` followed by the sections). Before the startup data arrives only a `Loading resources…` row shows, and a session with no sections to report renders no startup block at all. Toggle it at any time with either:

- `<Tab>` on the block in the history buffer (the same `<Tab>` that expands/collapses tool blocks under the cursor).
- `:PiToggleStartupDetails` / `pi.toggle_startup_details()`.

### What's in it

pi2.nvim pulls the startup content from the backend's `get_commands` RPC response and groups it into up to three built-in sections:

- **`[Skills]`** — skill commands (`skill:name`) loaded for this session, with their location (`[user]` / `[project]` / `[path]`) and source path.
- **`[Prompts]`** — prompt templates (`/name`) loaded for this session, with location and path.
- **`[Extensions]`** — commands registered by pi extensions, with their source paths.

Sections only appear when they have at least one entry, so a bare session with no skills or extensions just shows whatever exists.

> [!WARNING]
> The startup block is currently **incomplete**, and this is a pi engine limitation rather than something π² can fix on its own. The RPC interface only exposes a subset of what the session actually has loaded — for example, loaded extensions that don't register any `/commands` are not surfaced here (even though they're running and active), and memory files (`AGENTS.md`, etc.) aren't reported at all. Treat the block as a useful-but-partial snapshot until the protocol catches up. Until then, the most reliable way for an extension to advertise itself is via [extension startup announcements](extensions.md#extension-startup-announcements) — sending a `:startup` widget with whatever state it wants the user to see.
