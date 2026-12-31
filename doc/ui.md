# Interface

This page describes the screen: how the chat is laid out, what the side columns and panels hold,
what the statusline shows, and how a conversation is drawn in the history buffer. It covers the
stable half of the behaviour; the model and provider half lives in [Models & providers](models.md).
Every option named here is documented in the reference, [Configuration](configuration.md).

## Layout modes

The chat renders in one of two layouts, picked by `layout.default` (default `"side"`), per
invocation by `:Pi layout=side` / `:Pi layout=float`, or at any time with `:PiToggleLayout` — which
swaps the layout without losing the conversation.

| | side | float |
| --- | --- | --- |
| What it is | A three-column workspace inside the tab | A centered window stacked over the editor |
| Sizing | `layout.side.width` (chat column), `layout.side.position` | `layout.float.width` / `.height` / `.border` |
| Shipped | `width = 0.55`, `position = "left"` | `width = 120`, `height = 0.85`, `border = "rounded"` |

Any dimension below `1` is a fraction of the available space (`0.55` = 55 % of the editor width),
anything `>= 1` is a column or line count. `layout.side` and `layout.float` also accept a function
returning the table, so a size can be computed at open time from `vim.o.columns` / `vim.o.lines`
(deep-merged over the defaults).

**The agent owns the tab.** `layout.side.full_tab` defaults to `"always"`: `<leader>ap` turns the tab
you are in into the agent's workspace, and the buffer that was there comes back, with its cursor,
when the agent hides (`:PiToggleChat`, `:PiStop`). Code is something you look at on demand, not
something that permanently holds half the tab, and nothing the agent does takes width from its own
column. A tab with several windows is the exception: the agent opens a new tab instead of
squeezing into one window of your split.

In `"never"` mode `position` names the edge the chat column is carved out of: `"left"` (the
default) puts the chat on the left with your code to its right, `"right"` does the opposite; in
that split the chat column keeps `layout.side.width` and the remaining editor window absorbs the
rest.

### Taking over the tab (`full_tab`)

`layout.side.full_tab` picks one of three modes:

- `"always"` (default) — take over any single-window tab. This is what `<leader>ap` does out of the
  box: the tab becomes the agent's, the three columns are its whole content, and the buffer you were
  looking at returns unchanged when the agent hides.
- `"auto"` — take over only a tab whose single window shows an **unnamed, unmodified** buffer: a
  fresh `:tabnew` window, or a plugin start screen such as NvChad's `nvdash`. A tab that shows a
  file keeps the split layout instead.
- `"never"` — always the split layout: your file on one side, the chat on the other, and the chat
  column keeps `layout.side.width`.

A taken-over window is *borrowed*, not destroyed: `:PiToggleChat` / `:PiStop` hand it back with its
buffer, cursor and window options. A tab with **several windows** is never taken over — π² opens a
new tab for the session rather than destroying a split you built. In full-tab mode
`layout.side.width` is ignored: the chat column is the *flexible* one, absorbing whatever the side
columns leave, and the side columns are shrunk proportionally (a side column never takes more than
40 % of the editor width) so the chat column keeps at least 40 columns — `:checkhealth pi` reports
the resulting width and warns below that floor.

## The three columns

A session owns its tab, and the three columns fill it:

```text
+-----------------+------------------------------------+------------------+
| sessions list   | chat column                        | todo  (order 2)  |
|                 |                                    +------------------+
|  order 1        |  history     (pi-chat-history)     | tasks (order 3)  |
|  width 0.2      |  prompt      (pi-chat-prompt)      |                  |
|                 |  attachments (pi-chat-attachments) |                  |
|                 |  width 0.55                        |                  |
+-----------------+------------------------------------+------------------+
     left column                 chat                      right column
```

- **The chat column** holds three stacked panels: `history` (read-only), `prompt` (multi-line,
  auto-resizing between 5 and 15 rows) and `attachments` (present only while images are pending).
  Titles come from `panels.<panel>.title` (`π`, `prompt`, `attached`), and the prompt's title
  switches to `panels.prompt.bash_title` (`bash`) while the prompt starts with `!`.
- **Side columns** exist only while at least one panel holds them; a closing panel gives its width
  back to the chat column. Each panel picks its column with `position` (`sessions_list.position`,
  `todo.panel.position`, `tasks_panel.position`, `loop.panel.position`, `goal.panel.position`); `"top"` / `"bottom"` are
  legacy rows, not columns.
- **Stacking order** inside a column is `order`: `sessions_list.order = 1`, `loop.panel.order = 1`,
  `todo.panel.order = 2`, `goal.panel.order = 2`, `tasks_panel.order = 3`, `compaction.panel.order = 4`. Lower sits first
  (the top of a left/right column), which is why the plan sits *above* the background tasks on the
  right.
- **Column width** is owned by the first panel of that column in stacking order: the left column is
  `sessions_list.width` (`0.2`), the right one is `todo.panel.width` (`0.2`), or `loop.panel.width` /
  `goal.panel.width` (`0.2`) when that panel is on top, because the first panel of a column owns it.
  `0.55 + 0.2 + 0.2 = 0.95` leaves room for separators and winbars. Column height is shared among
  its panels proportionally; `todo.panel.height` (`0.5`) is the todo panel's share.

There is no editor column beside them: the tab belongs to the agent while it is open (see
[Where the chat opens](#taking-over-the-tab-fulltab)), and the buffer the tab held comes back when
the agent hides. `width 0.55` above is the split-layout figure — in a taken-over tab the chat
column takes whatever the side columns leave.

### Looking at code while the agent is open

The columns above fill the tab, so there is no leftover editor column to browse in — that is
deliberate, and the answer is never to shrink the agent. Code comes to you when you ask for it:

- **`gf` in the history** opens the path under the cursor in **its own tab** — a tool block's path,
  an `@path` mention, a `path:line` suffix, the full-output path in a bash truncation notice. It
  jumps to the indicated line when the row names one; `:q` closes the tab and puts you back where
  you were.
- **`:PiDiff`** reviews everything the session already changed, and `<CR>` on a row opens that
  changed line the same way, in its own tab. The pre-execution two-way review (below, with the
  permission extension) opens in its own tab too, so you can edit the proposal without touching the
  agent's columns.
- **`<leader>ap`** (`:PiToggleChat`) hides the agent and gives the tab back to the buffer that was
  in it; press it again and the conversation returns as you left it.
- **`gt` / `gT`** move between the agent's tab and any file tab you opened. Both stay live — a
  running session keeps streaming while you read a file.

## Panels

All six panels are toggled by their command and share one rule: `:PiToggleChat` hides and
re-shows the chat *and* the panels that were open, and reopening is per panel — a panel you closed
stays closed. Each panel is a window on a shared buffer with a stable filetype (`pi-sessions`,
`pi-todo`, `pi-tasks`, `pi-compactions`, `pi-loops`, `pi-goal`) that your own `FileType` autocmds can target.

### Sessions (`:PiSessions`)

Every live session — one per tab — in tabline order, with indented rows for its sub-sessions and a
status dot per row: blinking while the agent works, warning colour when it needs your attention,
green when a turn finished in a background tab, red for an error, steady dim when idle. The dot of
the tab you are looking at is drawn in the agent colour. When the listed sessions span two or more
worktrees, rows are grouped under a worktree header.

| Key | Action |
| --- | --- |
| `<CR>` / `o`, `a` / `i` | Jump to that session's tab — on a child row, bind this tab's chat to the child (the `a`/`i` pair also drops into Insert at the end of its prompt draft) |
| `r` / `s` / `c` / `d` | Rename / stats / compact / diff review of the row |
| `f` / `C` / `t` | Rewind to a past message, duplicate the branch, navigate the session tree |
| `p` | Preview in a read-only float (live stream if running, replay from disk otherwise) |
| `x` | Close what is under the cursor (sub-session process, session tab, every tab of a group) |
| `n` / `N` | New session in the row's checkout / pick a checkout of the row's repository |
| `<Tab>` / `za`, `zM` / `zR`, `H` / `h` | Fold or unfold a group or a parent's sub-sessions; collapse or expand all; toggle hidden (dormant) rows |
| `R` / `S` | Re-fetch names and worktrees / reorder the tabline into list order (`:PiSessionsSync`) |

`q` closes the panel; [Sessions](sessions.md) has the full key list. Options:
`sessions_list.mode` (`"follow"` the chat layout, or pin `"side"` / `"float"`), `auto_open`
(`true` — on screen whenever the chat opens), `width`, `height`, `float.*`, `collapse_subsessions`,
and the three `confirm_close_*` switches.

### Todo (`:PiTodo`)

The current session's `todo_write` checklist, mirrored live from every write and replayed from a
resumed session's file: a dim title line with the progress count (`Todo · 2/5 completed`), then
`✓` completed / `◐` in-progress / `○` pending rows. With an empty list it shows a short empty state
that says *why* it is empty (no session in this tab, nothing planned yet, or the list was cleared)
instead of dropping the header. `q` closes it.

Options: `todo.panel.position` (`"right"`), `width` (`0.2`), `height` (`0.5` of its column),
`auto_open` (`true` — opens when the list becomes non-empty), `open_with_chat` (`true` — on screen
the moment the chat opens), `hide_when_empty` (`true` — an *auto*-opened panel disappears when the
list empties, an explicitly opened one keeps its empty state).

### Tasks (`:PiTasks`)

Background bash tasks reported by the bundled background-tasks extension — dev servers, long builds
— running first, then the newest finished, with status dots, spinners and durations. See
[Usage → Background tasks](usage.md#background-tasks).

| Key | Action |
| --- | --- |
| `<CR>` / `o`, `a` / `i` | Open the task's output in a vsplit (cursor stays in the list) / open and focus it |
| `p` | Live preview in a float (press again to close) |
| `x` / `D` | Stop the task (confirms, SIGTERM → SIGKILL after 5 s) / delete a finished task's log |
| `A` / `R` / `q` / `?` | Toggle current-session and all-sessions view / redraw / close / keymap help |

Options: `tasks_panel.mode`, `position` (`"right"`), `width` (`0.2`), `open_with_chat` (`true`),
`auto_open` (`true` — opens when a task starts in the current tab).

### Compactions (`:PiCompactions`)

The current session's compaction timeline, newest first: one row per compaction with its reason
(`manual` / `threshold` / `overflow`), `before → after` occupancy, duration, cost and file counts.
`<CR>` jumps to the chat block, `gp` shows the summary in a float, `d` diffs it against the previous
compaction, `y` copies it, `r` re-runs it with the same focus, `q` closes, `?` shows the keys. It
opens as a float by default (`compaction.panel.mode = "float"`, 100 × 22); `mode = "side"` puts it
in the right column at `compaction.panel.order = 4`.

### Loops (`:PiLoop`)

`:PiLoop` (no arguments) or `pi.loops()` toggles the compact **Loops** panel: a live list of the
current tab session's **live** loops only (closed/history-only loops stay in the Loop Console) in
the shared `pi://loops` buffer (filetype `pi-loops`), with one window per tab. The panel uses the
shared side-panel header (`Loops · N active`, `N paused`, or both when mixed; `active` counts
running and waiting loops). When the tab has no session it shows `no session in this tab` with
`open one from :PiSessions`; with no live loops it shows `no active loops` with
`start one with /loop or n` and the `? help · q close` hint. Each row shows a status dot (with a
braille spinner while running), phase text with elapsed/countdown/paused/closed reason and failure
count, the task title, `R<n>` or `R<n>/<m>`, and the latest round's error or headline summary.
There is no loop id, prompt or metadata dump in the row. When the panel narrows, the result summary
is dropped first, then the title shrinks, and only when no meaningful title fits (for example at
16 columns) does the row collapse to the status-dot + phase/countdown line — no row ever overflows
the window. Highlights use `PiLoopsList*` for the dot/spinner/iteration/summary and `Normal` for
the title.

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

All keys are buffer-local on the `pi-loops` list buffer. Options: `loop.panel.position` (`"right"`),
`loop.panel.width` (`0.2`), `loop.panel.height` (`0.35`), `loop.panel.order` (`1`), `loop.panel.auto_open`
(`true` — opens when the current tab's session gets a loop; an auto-opened panel closes when the last
loop is removed unless focused), and `loop.panel.open_with_chat` (`false` — also open it together with
the chat). See [Usage → The Loops panel](usage.md#the-loops-panel) and
[Configuration → Layout and panels](configuration.md#layout-and-panels). Loops restored for a
reopened session appear in the panel when opened but do not auto-open it; `auto_open` still applies
when a loop starts.

### Loop Console (`:PiLoop console`)

`:PiLoop console` toggles the **Loop Console** task center, a centered float (filetype
`pi-loop-console`, configurable via `loop.console.width` / `.height` / `.border` — default 85% × 80%
of the usable editor area, with a minimum-size floor) rendering the current session's loop projection: live loops first, then closed
loops recorded in the persistent ledger, grouped under `Running`, `Waiting · Paused` and `Closed`.
Each task is one line carrying only its title (with a leading `▸` selection marker and a status dot: `●` running, `○` waiting, `◌` paused, `✗` failed, `◇` closed); phase,
iteration, elapsed/countdown or close reason, and the latest result live only in the detail pane.
The wide layout (window width >= 120 columns) shows the task list and the selected task's detail
side by side. Narrow layouts drill down: `<CR>` opens the task detail and `q`/`<Esc>`/`<BS>`
returns to the list. The header names the session and the selected task's workspace: the latest
round's workspace wins, then the loop's launch workspace, then the session cwd (and the session
cwd alone for an empty state); when ledger counts report truncation it adds `history truncated ·
N round(s), M event(s) dropped`. An empty session shows `No loops in this session` with a hint to
press `n` or run `:PiLoop form`.

The detail pane is the single status surface. It shows the full task title, phase, `R<n>[/<m>]`,
context, close reason when closed, elapsed or next-due timing, the schedule (`cron`/`tz` or
interval, `max`, `until`, `pace auto`), the full prompt wrapped up to 6 lines (with `… +N
line(s)`), the rounds ledger (newest first, capped at 12 with `… +N older round(s)`, plus `N
round(s) dropped by the ledger cap` when applicable, selection marker, outcome glyph/status/duration
and summary/error), the selected round's `headline`/`error`/`usage`, and the most recent 3
lifecycle events in `activity`. Rounds come from the shared `pi.loop.views` projection, so
history-only closed loops never show `running`: a ledger round still marked `running` without a
live owner is projected as `interrupted`.

| Key | Action |
| --- | --- |
| `q`, `<Esc>` | Close the console; in narrow detail view return to the task list |
| `<BS>` | In narrow detail view, return to the task list |
| `<CR>` | List (wide layout: the left column): select the task and move the cursor onto its first round row in the detail — never opens a preview. Narrow layout: the same, after drilling into the detail. Round row: open that round read-only |
| `o` | Open the selected round (current/latest when none is selected) read-only |
| `p` | Pause / resume the selected loop |
| `e` | Run the selected loop once now |
| `x` | Stop the selected loop (confirms; the current round continues) |
| `n` | New loop (Loop Builder form) |
| `R` | Refresh from the current projection |
| `?`, `g?` | Toggle the help overlay |

All keys are buffer-local on the `pi-loop-console` buffer and normal mode only. Moving the cursor
updates the selection; group headings and other non-task lines are skipped so one `j`/`k` moves
between tasks. `<CR>` on a task row walks INTO its detail — the task is selected and the cursor
lands on the first round row (the running round when there is one, else the newest), so the next
`j`/`k` walks the round list; a loop with no recorded rounds says so instead of moving. Opening a
round itself is `o` or `<CR>` on a round row. The selection bar (`PiLoopConsoleSelected`) stays
within the selected task row in
the left list column — it never crosses the separator or tints the detail pane — and the selected
round keeps its local slot marker. The whole-window `cursorline` is off. Everything is read-only
except those explicit controls: opening a round calls the sub-session viewer's read-only
`open_round`, and the console never spawns, revives or rebinds a session. The console loads lazily
and refreshes when the loop projection changes.

### Goal (`:PiGoal`)

`:PiGoal` (no arguments) or `pi.goals()` toggles the **Goal** panel: a read-only view of the current
tab session's single [goal](goal.md), in the shared side-panel container at the `goal.panel.*`
options (defaults: right column, `width = 0.2`, `height = 0.4`, `order = 2`, `auto_open = true` —
opens without stealing focus when the active session has an active goal — and `open_with_chat =
false`). With no session it shows the panel's empty state; with no goal it shows
`No goal in this session` (also when the tab has no session) with the detail `start one with /goal <objective> ...` and the `? help · q close` hint. With a goal it
shows the shared panel header — the goal glyph from `labels.goal_message` (default `◎`), the panel
name and the status (`◎ Goal · active`, or `◎ Goal · paused (<paused_reason>)`; the goal id is not
shown) — then rows for `Status`,
`Objective`, `Done when`, `Verify command`, `Budget` (`turns 3/10 · tokens 1.2M/2.0M · cost $0.42/$5.00 ·
wall 12m/2h`; a `0` limit renders as `unlimited`, and a dimension whose used value reached its limit is
highlighted with `PiGoalStatusPaused`), `Usage` (`1.2M tok · $0.42 · 12m` for the goal's own turns,
followed by `(evaluator 0.3M tok · $0.08)` for the evaluator calls; token figures are abbreviated as
`1.2k`/`1.3B`, durations as `12m`/`2h 05m`), the latest evaluator verdict (reason, evidence, next step, progress),
and the verdict history (newest first). A value stays on its label's row while it fits; when it does
not, the label keeps its own row and the value moves below it as a block indented one level deeper
(a nested row such as `reason` indents its block past its own label), and `Budget`/`Usage` break
between their dimensions rather than inside one. The wrapping happens in the renderer, so the panel
never falls back to column 0; the header chrome is clipped. Status and verdict rows use `PiGoalStatus` /
`PiGoalStatusPaused` / `PiGoalAchieved` / `PiGoalBlocked`; field labels use `PiGoalSection`.
Auto-open opens the panel for an active goal in the current tab without stealing focus and
remembers a goal you closed, so the same goal does not pop open again. `goal.panel.open_with_chat`
opens it through the same non-focusing auto mode, so showing the chat never steals the cursor or
clears that closed-goal memory.

| Key | Action |
| --- | --- |
| `<Space>` | Pause / resume the current goal |
| `e` | Open the Goal form (`/goal edit`) |
| `x` | Clear the goal (the backend shows its confirmation dialog first) |
| `q` | Close the panel |
| `<Esc>` | Close the panel |
| `?` | Toggle the help overlay |

All keys are buffer-local on the `pi-goal` panel buffer;
`?` opens a focusless help float
titled ` goal ` listing `<Space>` pause/resume, `e` edit, `x` clear, `q` / `<Esc>` close and `?` help.
The Goal form is a separate read-only, single-screen modal float (title `Edit goal`, filetype
`pi-goal-form`) opened by `/goal edit`, `:PiGoal edit` or `e` in the Goal panel; it needs an existing
goal (otherwise it warns `No goal to edit; start one with /goal <objective> ...`). One form is kept
per tab: opening it again focuses the existing float. It is normal-mode only (the read-only buffer
refuses insert mode), and cancelling restores insert mode when it was opened from insert mode.
The rows are **Objective** (required, multiline), **Done when** (optional), **Turns** (non-negative
integer; empty falls back to `goal.default_turns` and shows the placeholder `(default N)`),
**Tokens** (non-negative integer token budget; empty = unlimited), **Cost** (non-negative USD amount,
fractions allowed; empty = unlimited), **Time** (duration budget like `90s`, `10m`, `2h`, `1d`;
empty = unlimited), **Verify** (optional shell command), and the **Save goal** action row. Newlines in Objective are
shown flattened on its row but preserved when saved. Each row renders its label with
`PiGoalFormLabel` and its value with `PiGoalFormValue`; the selected row gets a
`PiGoalFormSelected` line highlight. Below the rows, in order, the selected row's hint/example and
the key hint line `j/k move · <CR> edit · s save · q cancel` use `PiGoalFormHint`, and an
`Error: <message>` line for invalid values or a failed submit uses `PiGoalFormError`; the float
window uses `PiGoalFormTitle` as its `FloatTitle`. Validation runs live while editing (empty
objective -> `objective is required`; turns and tokens must be non-negative integers, cost a
non-negative number, time a duration like `2h`), a rejected submit
keeps the float open, selects the offending field and shows the error line, and a failed send
keeps it open with the error line. Submitting sends the same `/goal __update <base64url(json)>`
payload, preserves id/state/counters/history/evaluator usage, and closes the float on success.

| Key | Action |
| --- | --- |
| `j` / `k` | Move down / up between the rows, without wrapping |
| `<CR>` | Edit the selected field in an input dialog (multiline for Objective), or submit on the **Save goal** row |
| `s` | Submit the form |
| `q`, `<Esc>` | Cancel and close the form with no change to the goal |

All keys are buffer-local on the `pi-goal-form` buffer. See [Goal → Form](goal.md#form-goal-edit),
[Usage → Goal](usage.md#goal), [Keymaps → Goal form](keymaps.md#goal-form-goal-edit-pigoal-edit)
and [Configuration → Layout and panels](configuration.md#layout-and-panels).

### Loop builder (`/loop`, `:PiLoop form`)

The **Loop Builder** is a single-screen modal form float (title `Loop Builder`, filetype
`pi-loop-form`) opened by bare `/loop` in the prompt, `:PiLoop form`, or `n` in the Loops panel.
It collects the same start options as the `/loop <args>` / `:PiLoop start` grammar and starts the
loop through the same `pi.loop.start` path. It is normal-mode only (the read-only buffer refuses
insert mode) and one form is kept per tab: opening it again focuses the existing form. With no
active session it warns `No active session` and opens nothing.

The rows are **Schedule** (`interval` / `cron` / `at`), **Interval**, **Cron**, **At**, **Time zone**,
**Pace** (`fixed` / `auto`), **Context** (`reuse` / `fresh`), **Max rounds**, **Expires in**,
**Until marker**, **Prompt** (multiline), and the **Start loop** action row. Visibility is
dynamic: the schedule choice shows only Interval, Cron or At and shows Time zone for `cron`/`at`
only; Pace offers `auto` only for interval schedules (switching to cron/at settles it to `fixed`).
Empty values show a placeholder naming the backing default (interval from `loop.default_interval_ms`,
context from `loop.context`, default prompt from `loop.md`/builtin, and so on).

Each row renders its label with `PiLoopFormLabel` and its value with `PiLoopFormValue`; the selected
row gets a `PiLoopFormSelected` line highlight. Below the rows, the selected field's hint (or the
Start-loop hint) and the key hint use `PiLoopFormHint`, live validation errors use `PiLoopFormError`,
warnings use `PiWarning`, and a valid form shows a one-line `PiLoopFormSummary` of what will start.
Validation runs the same option validator as the CLI while editing, so invalid combinations are
visible before submitting; a rejected submit keeps the form open with the error, and a successful
submit closes it. The float's width is decided when the form opens from all field hints and the
summary, so moving between rows with `j`/`k` never changes the width or horizontal position; a
long value or error can grow it up to `dialog.max_width`, and it only grows while the form stays
open.

| Key | Action |
| --- | --- |
| `j` / `k` | Move down / up between the visible fields and the Start loop row |
| `<CR>` | Edit the selected text field, open the select dialog for a choice field, or submit on the Start loop row |
| `s` | Submit the form and start the loop |
| `q`, `<Esc>` | Cancel and close the form with no side effects |

All keys are buffer-local on the `pi-loop-form` buffer. Cancelling (including closing the float by
other means) creates no loop and restores insert mode when the form was opened from insert mode;
submitting starts the loop via `pi.loop.start` (with the usual notifications) and closes the form.
See [Usage → Loop Builder form](usage.md#loop-builder-form).

## Statusline

The statusline is pinned to the bottom of the prompt buffer, in three groups:
`statusline.layout.left` / `.center` / `.right`. Each group is a list of built-in component names,
literal separators (any other string), or custom component functions. A component with nothing to
show is skipped **together with its separator**. The center group is centered and has priority: on
a narrow window the left and right groups are truncated into what remains.

The shipped groups are `left = { context, attention, queue, goal, loop, compaction }`, `center = { spinner }`,
`right = { model, " · ", thinking }`, so a busy turn reads
`63.9%/200k  ⏵ 1  󰏗 37k   ⠋ Working… 12s   deepseek-flash@cpa · max`.
| Component | Config keys (`statusline.components.*`) | Shows |
| --- | --- | --- |
| `context` | `icon`, `warn = 70`, `error = 90` | Context usage, `63.9%/200k` — `?/200k` while unknown; coloured past the thresholds |
| `attention` / `queue` | `attention.icon`, `attention.hidden_icon`, `attention.counter = false`, `queue.icon` | Pending attention requests (`󰵚`, `󰵚 2` with `counter`, `󰆆` while every one is minimized) / queued steer and follow-up messages |
| `loop` | — (glyph from `labels.loop_message`) | Active timed loops (closed loops never contribute): hidden when there are none. With a running fresh round it shows that task — `⏵ <title> · R<n>[/<m>] · <status> [mm:ss]` (or without a title `⏵ R<n> <status>`), `⏸` when paused — highlighted by round outcome (`PiLoopRoundRunning` / `PiLoopRoundSuccess` / `PiLoopRoundFailed` / `PiLoopRoundAborted` / `PiLoopRoundInterrupted`, `PiLoopCardWarn` for paused, `PiLoopCardMeta` for waiting). Otherwise nested active counts: all paused `⏸ N paused` (`PiLoopCardWarn`); one waiting `↻ 1 active · waiting · next mm:ss` (`PiLoopCardMeta`); multiple `↻ N active` plus ` · N running` / ` · N waiting` / ` · N paused` parts (`PiLoopRoundRunning` when anything runs, else `PiLoopCardMeta`). Glyph from `labels.loop_message` (default `↻`). See [Usage → Loops](usage.md#loops) and [Usage → Statusline](usage.md#statusline) |
| `goal` | — (glyph from `labels.goal_message`) | The current session's goal: hidden when none; active `◎ turns_used/max_turns` (or `◎ turns_used` when `max_turns = 0`), paused appends `⏸` followed by the optional `budget_hit` dimension when set (e.g. `◎ 3/100 ⏸ tokens`), achieved `◎ done` (visually hidden once the next ordinary user message is dispatched; the goal remains `achieved`), blocked `◎ blocked` (stays until resume/clear); highlighted by `PiGoalStatus` / `PiGoalStatusPaused` / `PiGoalAchieved` / `PiGoalBlocked`. See [Goal](goal.md) and [Usage → Statusline](usage.md#statusline) |
| `compaction` | `icon = false`, `countdown = "near"`, `near = 80` | Auto-compaction is on; with `countdown` it also carries the distance to the threshold (`󰏗 37k`) — the shipped `"near"` only past `near` percent |
| `spinner` | `spinner` (top level) | Busy spinner with the run's elapsed time and current status. When two or more tool calls are running concurrently it appends a `· N tools` suffix (`⠋ Working… 12s · 2 tools`); a single running tool is left unannotated. The suffix is pushed as soon as the running count changes, not on the next spinner tick |
| `model` / `thinking` | `icon = false`, `provider = "ambiguous"`, `provider_aliases = { cliproxyapi = "cpa" }` / `icon = false`, `colored = true`, `levels.<level>.{icon,text,hl}` | Active model with the provider suffix attached under the default `provider = "ambiguous"` (`@<alias>`, e.g. `deepseek-flash@cpa`; `@<alias>:<host>` for endpoint ambiguity) — soft-dropped on narrow windows; `"always"` attaches `@<alias>` unconditionally and `"never"` hides it — and the active thinking level as a full lowercase word (`off`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`), coloured per level by default |
| `tokens` / `cache` / `cost` | `icon` each | Session token totals, prompt-cache read/write totals, cost (hidden at zero) |

Custom components are `function(state)` returning a string, a `{ text, hl }` chunk, a list of
chunks, or `nil` to hide — see [Usage → Statusline](usage.md#statusline).


## History rendering

### Messages

Your own message blocks carry `labels.user_message` and a timestamp (`timestamp_format`, default
`%b %-d, %H:%M` — locale month, day and time, no year) and are rendered as a **right-aligned
box** (`user_message_align = "right"`), so the conversation reads top-down like a chat
application. Two bounds keep the box readable:

- `user_message_max_width` (`0.75`) — at most 75 % of the history width; a fraction (`<= 1`) or a
  column count, `0` disables the cap (body lines wider than the cap word-wrap).
- `user_message_min_width` (`24`) — a floor, so a two-word message does not collapse into a sliver.

The text inside the box stays left-aligned; only the box hugs the right edge. Set
`user_message_align = "left"` for the flush-left form. Both bounds are decided when a message is
rendered, so a change applies to messages that arrive after it. The agent's text streams in below
with `labels.agent_response`; system notices use `labels.system_error` / `labels.error`.

In the default grouped layout that agent label is drawn **once per user turn**; a later assistant
message of the same turn continues under it with no second label (see
[Assistant runs](#assistant-runs)).

### Loop task cards

Loop lifecycle events render as **in-place task cards** in the chat history instead of one line per
event. The first event for a loop appends its card, later events replace the card's anchored rows in
place (the top level row count never grows with events), and separate loops keep separate cards
even when their prompts or messages match. The card is derived from the shared `pi.loop_view`
projection and never shows the loop id, raw event message, full prompt or logs; without a
projection it safely degrades to the event's title, iteration and lifecycle kind.

A collapsed card has a header row (`● <title> · <phase> · R<n>[/<m>]` or `○`/`⏸`/`✗`/`■`/`◌` for
waiting/paused/failed/closed/unknown) and one result row for the latest round (glyph `↻` running,
`✓` finished, `✗` failed, `⚠` aborted/interrupted, `·` unknown, plus duration and a truncated
summary; a stopped fresh loop whose round is still running reads
`⚠ stopped — round continues in background`). While the active round is running the header already
shows `running <elapsed>`, so the duplicate `↻ running …` result row is omitted (header + footer
only); a non-active running round keeps its row. Expanded, a result round already listed in the
round rows is not repeated as a standalone result row (the result row returns when `max_rounds`
truncation hides that round). A footer line hints `▸ N rounds · <CR> expand`
when the ledger has rounds or `▾ <CR> collapse` when expanded, and adds `ledger truncated` when
the ledger caps dropped data. Pressing `<CR>` on any row of a card toggles it in place: expanded
lists one row per ledger round (newest first, capped at 20, then `… +N more rounds`). Long result
text wraps within the history width with two-space continuation indent. Closed loops update their
existing card in place with the close reason (`max iterations`, `until met`, `expired`, `stopped`,
`failed`, …) rather than appending a new card row; closing never paints a green success glyph for
max-iterations or a stopped loop. Card highlights are `PiLoopCardTitle` / `PiLoopCardMeta` /
`PiLoopCardResult` / `PiLoopCardError` / `PiLoopCardWarn` / `PiLoopCardMuted`, with `gL` on a card
opening the [Loop Console](#loop-console-piloop-console) at that loop. See
[Highlight groups → Loop task views](highlight-groups.md#loop-task-views).

### Assistant runs

`assistant_render` decides how a turn's assistant messages are laid out.

- `"grouped"` (default) — one agent label per turn, and every maximal run of consecutive thinking
  blocks and tool calls between two prose runs becomes **one summary row**. A run spans
  assistant-message boundaries within a turn: consecutive assistant messages carrying only thinking
  and tool calls merge into one run, and a replayed or resumed session groups them exactly like a
  live one:

  ```
  ▸ 2 bash, edit · 1 thought · 4s · 1 failed
     󰆍 bash  bun test tests/auth_spec.lua — rejects an expired token
    󰏫 edit  src/auth.ts  +4 -2
  ```

  The row reads the fold glyph then the parts that have something to say: the tool breakdown in first-appearance order with repeats counted
  (`2 reads, grep`), the thought count (`1 thought` / `2 thoughts`), the run's own wall time
  (`320ms` / `1.2s`) and `N failed`. Wall time is monotonic time from the first member's start to
  the last tool's end while live; on replay it is derived from the session's recorded timestamps
  (assistant message start to the last finished tool or assistant message end), not the replay
  clock, and is omitted when a legacy record carries no timing data. An aborted run instead shows
  an explicit `aborted` in the duration's place and no duration (deterministic rendering: `N failed`,
  pinned failure rows and emission order, no `…ms`).
  A sub-millisecond span is never rendered as `0ms`, and expanded member tool blocks keep their own
  `Took …` from recorded `durationMs`. Nothing actionable hides: failed calls stay visible as one
  pinned row each (never merged or capped), followed by a per-file ledger of the files the run
  changed successfully — one row per file with its verbs (`write, 2 edits`), workspace-relative
  path and summed diffstat, optionally under a factored directory header, capped by
  `assistant_files_max` (default `10`, `0` = every file) with a `⋯ +N more files` row. A failed
  call row reads `   <icon> <tool>  <core-parameter detail> — <why>` (single ` — ` without a detail; the
  failure glyph defaults to ``, configurable via `labels.tool_failure`); a duplicate leading
  failure mark in the reason (`✗`, `✘`, `✕`, `×` or the configured label) is stripped,
  `edit`/`write` details use the workspace-relative path, and an empty/non-text failure falls back
  to its status (`error`/`rejected`/`aborted`). Every pinned row — failure rows, directory header,
  file rows and the cap row — is width-fitted to one line within `max(20, history-width - 1)`
  display columns: the directory path is middle-elided keeping its trailing `/`, a file row keeps
  its icon/verbs head and right-hand diffstat while middle-eliding the path tail, and on a
  failure row the reason has priority (middle-elided with one `…`) while a long input detail is
  elided or dropped at narrow widths (below a 16-column / 30% share). A window resize re-fits
  collapsed pinned rows automatically, preserving `<Tab>`/`gf`/copy state. A successful `read`, a
  passing `bash` and a thought get no row at all; failed calls and no-op edits contribute nothing
  to the ledger. `<Tab>` on the summary row (or on a pinned row) expands the run into the original
  member blocks in emission order — thinking one-liners and tool blocks with their own thresholds
  — and collapses it again; `<Tab>` on a member row still toggles that member. A failed member's
  expanded block footer shows the same stripped reason as one width-fitted line
  (`  <reason>`) only when the block body does not already show that reason; when the body
  contains it (e.g. a failing `bash` whose output line is the reason) the footer degrades to the
  classic whole-row status line (`  <status>`, also used in classic mode and breaker tools), with
  the glyph (and degraded whole row) in `PiToolError`, reason in `PiToolCall` and line background
  in `PiToolBody`. Expanded member state
  (live updates and member toggles) survives collapse → re-expand losslessly, and a late member
  end event never consumes or deletes prose/user content rendered after the sealed run. While a
  run is collapsed its member blocks are not rendered into the buffer (events update the run's
  state and the summary/pinned rows only); the first `<Tab>` materializes them from the recorded
  member data, and a later collapse captures the expanded view so the next expand restores it
  directly. `pi.toggle_history_blocks()` covers runs too, and the copy key (`gy`) on a run copies
  the members' source text, not the summary line. The summary row carries no thinking icon — a
  thinking block inside the run is counted by the `N thought(s)` part. Colours: fold glyph in
  `PiToolBorder`, text in `PiToolHeader` (a live run's spinner after the fold is `PiToolRunning`);
  pinned failure rows are segmented — glyph `PiToolError`, icon/name `PiToolHeader`, gaps/` — `
  `PiToolStatus`, detail/reason `PiToolCall` (never a whole-row error highlight); pinned file rows
  use `PiToolHeader` / `PiToolCall`; the directory header and cap row use `PiToolStatus`; the
  expanded footer uses `PiToolError` / `PiToolCall` on `PiToolBody` — no new groups.
- `"classic"` — the flat waterfall: one label per assistant message, every thinking block and tool
  block on its own rows, nothing combined.

While a run is still **open** — the current turn's assistant has not sealed it — the summary row
carries an animated spinner right after its fold glyph, and a **live activity row** is drawn just
below it, as virtual lines on it:

```
▸ ⠋ 2 bash, find, dispatch_subagents
  󰆍 bash  git status --short --branch · 1.4s
  󰟶 thinking…
```

- One row per executing tool call, oldest first: after the two-space indent the tool's own icon and
  display name in `PiToolHeader`, a one-line detail of the call's core parameters in `PiToolCall`
  (its query, url, claim, pattern, task label or message summary — the RPC tool name is never
  changed, optional flags such as timeouts are not added, and `read`/`edit`/`write` paths are
  workspace-relative), and past three concurrent calls a ` (+N)` on the last tool row in
  `PiToolStatus`. While a thought is streaming it always keeps the last row, so at most two tool
  rows show and ` (+N)` counts only the hidden tools. The activity rows carry no
  spinner, so each icon sits in the same column as a pinned row's icon.
- The streaming thought gets its own row, always the last one, after the calls, with the thinking icon
  (`labels.thinking`) in `PiThinking` and a rolling tail of the text being generated in
  `PiThinkingPreview` — or `thinking…` before text arrives. With the run open and nothing executing,
  the row reads `working…` in `PiToolStatus`.
- The spinner is drawn inline on the summary row after the fold glyph, in `PiToolRunning`, and
  advances with the same `spinner` option (preset and `refresh_rate`) as the statusline and running
  tool headers. It is inline virtual text, so the summary row's buffer text stays the canonical
  `▸ <parts>` (no duration, no thinking icon); each activity row begins with the two-space indent in
  `PiToolStatus` and its own icon. The run's live elapsed time is appended to the first activity row
  (` · 1.4s`), so it ticks up while a long call runs — while live, the summary row itself omits the
  duration.
- Rows are capped to the window width and shortened with `…` — a tool detail is middle-elided
  (head and tail kept, tail-heavy), the thinking preview keeps its tail — so they fit without
  clipping at the edge. The budget is computed
  with `vim.fn.strdisplaywidth` and assumes single-cell glyphs (the default `ambiwidth=single` and a
  single-width Nerd Font); with `ambiwidth=double` or a double-width icon font a row can be one or
  more cells wider than the window, and because virtual lines do not wrap its tail (the elapsed
  time / ` (+N)`) may clip.

Sealing the run — the turn end, a following user message, prose/system/error/compaction content,
abort, or a breaker tool — removes the activity row and the summary spinner and restores the static
summary (`▸ 2 bash · 1 thought · 8.4s`) with the duration back in its usual place.
Replayed/historical sessions never show it and their summary rows carry no thinking icon either;
`assistant_render = "classic"` is unaffected. Reattaching a live view — switching to a sub-session
view and back while a run is in flight — keeps the in-flight run live: the unfinished tail run is
revived from the replayed transcript, so its spinner, activity row and elapsed clock continue and
later live events land on that same run; replayed/historical sessions (resume from disk, detached
preview) stay static. `<Tab>` keeps the activity row: it always sits below
the summary row, collapsed or expanded. Because the activity row is virtual lines and the spinner is
inline virtual text, the buffer holds the static summary — a yank or `:PiCopy` returns the source
text and the turn's undo/`changelist` is untouched. No new highlight groups: the summary row keeps
`PiToolBorder` / `PiToolHeader`, its live spinner reuses `PiToolRunning`, and the activity rows use
the existing `PiThinking`, `PiThinkingPreview`, `PiToolHeader`, `PiToolCall` and `PiToolStatus`.

A run ends at prose, at `ask` / `todo_write`, at a direct `!` bash and at the turn end; those render
standalone. An assistant-message boundary inside a turn does not end a run, and parallel tool calls
of one assistant message join one run in emission order. In grouped mode an end event for an unknown
`toolCallId` (its start was never seen) joins the open run — or opens a new run after prose or a
sealed run — counts in the summary and expands to its own block with output, instead of becoming a
standalone ghost row; breaker tools such as `ask` / `todo_write` stay standalone. The option is read at render time, so a switch applies to the content drawn after it —
the history already on screen keeps its layout until it is re-rendered (a resume, a reload, a layout
toggle).

### Thinking blocks

A thinking block is a **single header line** with an inline preview of the content (truncated to the
window), `labels.thinking` at its left. While the model streams the preview rolls; when it finishes
it freezes to a head summary. A measured block under one second shows a bare `Thought` (no
fabricated `0s`); `1..59s` shows `Thought for Ns` and a minute or more shows `Thought for Nm NNs`.
Unmeasured (replayed) blocks also show a bare `Thought`. An empty (signature-only) thinking block
in classic mode leaves no header row, blank spacing or block record at all. `<Tab>` on the header expands the full text and collapses it again.
Visibility is `show_thinking` (`true`) and `:PiToggleThinking` toggles it for the current session —
a view setting only, nothing changes on the engine side.

In the grouped layout a thinking block is a member of a [run](#assistant-runs): while the run is
collapsed it costs one `· 1 thought` and no row of its own, and its header appears only when the run
is expanded (still one line, still `<Tab>`-expandable). `show_thinking = false` hides the header;
the run's thought count stays, because the model did think. An empty thinking block (no text —
e.g. a signature-only tail) is the exception: it creates no run and no count at all. A thinking
block that trails the final-answer text of the same message likewise never opens a run after the
prose — when empty it vanishes, and when non-empty it only adds to the just-sealed run's thought
count without rendering a member block.

### Tool blocks

Each tool call renders as a block: a header row with the tool's icon, name and input summary, a fold
indicator (`▾` expanded, `▸` collapsed) for collapsible tools — `always_expanded` tools
(`ask`/`edit`/`write`/`todo_write`) carry a plain two-space indent instead of a fold glyph, since
`<Tab>` has nothing to toggle on them — then the indented input and output. A spinner animates on
the header while the tool runs, and a finished call shows its duration (`Took 1.2s`) where the
engine reports one.
- **Concurrent calls**: pi's backend runs the tool calls of one assistant message in parallel by
  default (since pi 0.58), and π² renders each call as its own block in **emission order** — the
  order the calls were issued. Completion never reorders rows: a faster, later call finishing first
  keeps its row below the earlier one. Each running call has its own spinner, and every block's
  live output, final output and footer stay inside its own header-to-footer range. A tool end whose
  call was never started synthesizes its own block instead of writing under the block above in the
  classic layout; in the grouped layout it joins the open run (or opens one after prose or a sealed
  run; breaker tools like `ask` / `todo_write` stay standalone), counts in the summary and expands
  to its block with output. Parallel calls of one assistant message are members of one run in
  emission order, while a batch containing a tool declared `executionMode: "sequential"` runs
  sequentially (see [Troubleshooting](troubleshooting.md#concurrent-tool-calls)); no setting
  forces either mode. Side
  effects follow the same emission order: there is one Neovim quickfix list with global
  emission-order precedence across sessions and tabs, so a late-completing earlier search call
  (even one emitted in another tab) cannot overwrite a later-emitted call's list, and same-tick
  file reload notifications coalesce into one message (see [Quickfix](usage.md#quickfix) and
  [Buffer reload](usage.md#buffer-reload)). The real-backend proof is `make e2e-parallel-tools`
  (`scripts/e2e/parallel_tools.lua`): it asserts plain two-call overlap and, in a second scenario,
  interleaved streaming where both calls emit `tool_execution_update` while the other runs and
  each block's live and final rows stay in its own range.
- **Inline tools** stay on one line however large the payload — `read` is the canonical case
  (`read tools.lua (42 lines)`). Consecutive inline calls are grouped without blank lines.
- **Full blocks** carry the payload: `bash`, `edit`, `write`, the search tools (`grep`, `find`,
  `ls`), background-task tools, `codemode`, and anything without a dedicated renderer.
- **Collapse thresholds** are per tool: `input_visible` / `output_visible` is how much input and
  output survives collapsing (the rest becomes `+N lines` / `…N lines`). Shipped: `bash` and the
  search tools 1/1, background-task tools 1–2 / 6–12, `codemode` 1/3. `<Tab>` toggles a block.
  **Never folding** (`always_expanded`, so no auto-collapse and no width elision either):
  `todo_write`, `edit` and `write` — the checklist and the diff are the content — and the inline
  sub-agent tools.
- **In a run** a tool call is normally a [run member](#assistant-runs): collapsed, it contributes to
  the summary row (a failed call keeps a pinned failure row, and successful `edit` / `write` calls
  aggregate into one ledger row per file); expanded, it is the block described above. While it executes, the run's live activity row names it with the same
  icon and detail (`󰆍 bash  git status --short --branch`) — see [Assistant runs](#assistant-runs).
  Concurrent calls are members of the same run in emission order; a
  late member end updates only that run's rows and never touches content after the sealed run. With
  `assistant_render = "classic"` every call is its own block.
- **Colours**: ANSI SGR sequences in tool output become real highlights; the escape bytes never
  reach the buffer.

### Turn markers

`turn_separator` (`true`) inserts one extra blank line between turns — whitespace only, no rule. A goal-turn
note is a caption: one blank line above it, then the assistant turn follows with no blank line between — its
label row immediately below in classic mode, or the turn's first content row in grouped mode.
`turn_stats` (`true`) appends the run's generation speed to the completion marker as inline virtual
text: `· 12s`, or `· 12s · 58 tok/s` when a rate is measurable. A run under a second gets no
duration unless it also has a rate, and a run with no meaningful number gets no marker. This marker
is the **turn's** clock; the `4s` inside a [run summary](#assistant-runs) is that run's own wall
time, from its first member to its last finished tool.

### Startup block

At the top of every conversation π² renders a startup block: what the session has loaded, grouped
as `[Skills]`, `[Prompts]` and `[Extensions]` with source paths. Collapsed it is a single row
(`▸ Loaded resources: …`, `PiStartupDetail`); expanded it starts with `▾ Loaded resources:` followed
by the sections. Before the data arrives only a `Loading resources…` row (`PiStartupHint`) shows, and
a loaded session with no sections renders no startup block at all (there is nothing to toggle).
It starts **collapsed** by default (`expand_startup_details = false`), so the first screen is the
conversation. `<Tab>` on it expands it, as does `:PiToggleStartupDetails`.

## Markdown rendering

`render.engine` picks how assistant prose is drawn:

| Value | What renders it |
| --- | --- |
| `"render-markdown"` (default) | [render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim) — rendered headings, bullets, code-block chrome and links. π² only appends its `pi-chat-history` filetype to that plugin's active `file_types`; the rest of your configuration is untouched |
| `"builtin"` | Treesitter markdown highlighting plus π²'s own drawing for tables, labels and tool blocks |

render-markdown.nvim is therefore a dependency of the default configuration — add it to your plugin
spec ([Getting started](getting-started.md#install)). If it is missing while
`engine = "render-markdown"`, π² warns once and falls back to the built-in renderer, and
`:checkhealth pi` names the mismatch.

With `"render-markdown"` π² also turns off Neovim's per-row `conceal_lines`
re-highlight pass on the history buffer's treesitter highlighter, once one is
attached (`conceal_lines` otherwise re-parses every visible row on every streamed
flush). Nothing visible changes — the code-block folding comes from
render-markdown's own marks, not from that pass — and no option is involved.

## Icons and highlights

Every glyph comes from `labels.*`, so a different icon set means editing this table instead of
patching renderers:

| Key | Shipped glyph | Where it appears |
| --- | --- | --- |
| `user_message` | `` | Your message block |
| `agent_response` | `󰚩` | Assistant text block |
| `system_error` | `󱚟` | System notices |
| `tool` | `󰻂` | Tool block fallback icon (common tools have their own) |
| `tool_success` / `tool_failure` | `` / `` | Tool status (failure mark also used in pinned failure rows and grouped failure footers) |
| `steer_message` / `follow_up_message` | `󰾘` / `󱇼` | Queued steering / follow-up message |
| `vision_pending` | `󰈈` | Image being described by the vision fallback |
| `thinking` | `󰟶` | Thinking block header / live streaming-thought row |
| `compaction` | `󰏗` | Compaction summary block |
| `attachment` / `attachments` | `` / `` | One pending attachment / the attachments panel |
| `error` | `` | Error block |

Colours are highlight groups, not literals: `PiChatHistory*` for the history, `PiStatusLine*` for
the statusline, `PiSessionsList*` for the session dots, `PiPanelTitle` for panel headers. The full
table, with each group's default derivation, is [Highlight groups](highlight-groups.md).

## Make it look like this

The shipped three-column screen, written out. `require("pi").setup({})` gives you exactly this —
the block is here as a copy-paste starting point rather than a scavenger hunt:

```lua
require("pi").setup({
    layout = {
        default = "side",
        side = { position = "left", width = 0.55, full_tab = "always" },
        float = { width = 120, height = 0.85, border = "rounded" },
    },
    sessions_list = { auto_open = true, position = "left", width = 0.2, order = 1 },
    todo = { panel = { auto_open = true, open_with_chat = true, position = "right", width = 0.2, order = 2 } },
    tasks_panel = { auto_open = true, open_with_chat = true, position = "right", width = 0.2, order = 3 },
    compaction = { panel = { order = 4 } },
    user_message_align = "right",
    user_message_max_width = 0.75,
    user_message_min_width = 24,
    expand_startup_details = false,
    show_thinking = true,
    turn_separator = true,
    turn_stats = true,
    render = { engine = "render-markdown" },
    statusline = {
        layout = {
            left = { "context", "  ", "attention", "  ", "queue", "  ", "goal", "  ", "loop", "  ", "compaction" },
            center = { "spinner" },
            right = { "model", " · ", "thinking" },
        },
        components = {
            compaction = { icon = false, countdown = "near", near = 80 },
            model = { icon = false, provider = "ambiguous", provider_aliases = { cliproxyapi = "cpa" } },
            thinking = { icon = false, colored = true },
        },
    },
})
```

From there the usual next edits are a different `layout.default` (float on a laptop screen), a
pinned model ([Models & providers](models.md)), and your own entry keys ([Keymaps](keymaps.md)).
