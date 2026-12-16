# π² — Visual Design Specification

> **Quiet hierarchy.** A conversation is read, not scanned like code. The screen
> should not announce its own machinery: differentiation comes from colour
> temperature, indentation and rhythm, not from boxes around everything.
>
> A chat log is a sequence of voices. π² gives each voice one visual weight, and
> spends structure only where it buys legibility.

This document is the visual contract behind `lua/pi/ui/`. It states intent and the
rules that follow from it; the exact key list and option semantics live in
[Interface](doc/ui.md) and [Configuration](doc/configuration.md), and the full
highlight table is [Highlight groups](doc/highlight-groups.md). Every metric and
option named here is readable from the `lua/pi/config.lua` defaults; highlight
names are the ones defined in `lua/pi/ui/highlights.lua`.

---

## 1 · Principles

| # | Principle | What it means in practice |
|---|-----------|---------------------------|
| 1 | **Silence is the default** | Nothing announces itself: no success banner, no idle animation, no persistent spinner. Silence means it worked. |
| 2 | **Colour goes on text** | Role is carried by foreground colour; no block is framed. The only drawn frame is the error rail (§7.2). |
| 3 | **Whitespace is the separator** | Turns are divided by an extra blank line, never by a rule or a glyph. |
| 4 | **One weight per voice** | User, agent, tool, thinking, system. No two voices share the same weight. |
| 5 | **Finished work yields the screen** | A successful tool has a blank footer; a finished turn is one muted marker. Neither competes with what comes next. |
| 6 | **Derive, never hardcode** | Every UI colour is resolved from the active colorscheme through `nvim_get_hl`. |
| 7 | **One glyph family** | Nerd Font icons from `labels.*`, plus a small fixed vocabulary of state marks. No emoji, no mixed sets. |

The hierarchy they produce:

```
loud     error rail · role icons · tool header
medium   user body · agent prose
quiet    tool body · thinking · timestamps · metadata
silent   successful tools · turn gaps · panel chrome
```

---

## 2 · Screen geometry

### 2.1 Three ways to occupy the editor

| Mode | Shape | Defaults |
|------|-------|----------|
| **side** | A column of the tab: chat plus the side panels docked around it | `layout.side.width = 0.55`, `position = "left"` |
| **float** | A centred vertical stack over the editor: history, prompt, attachments | `layout.float.width = 120`, `height = 0.85`, `border = "rounded"` |
| **zen** | A full-screen dimmed backdrop with one centred prompt column | `zen.width` → `textwidth` → `80` |

Any size below `1` is a fraction of the available space; `>= 1` is columns or
lines. In **side** mode the agent owns the tab: `layout.side.full_tab = "always"`
(the default) takes over any single-window tab, and the buffer it borrowed comes
back when the agent hides. A tab with several windows is not taken over — the
session opens its own tab. The chat column absorbs whatever the side columns
leave, and the side columns shrink proportionally (never above 40 % of the width,
never leaving the chat below 40 columns). `"never"` keeps the split layout, with
the chat on the `position` edge and the editor keeping the rest.

### 2.2 The three-column workspace

```
+-----------------+------------------------------------+------------------+
| sessions        | chat column                        | todo    (2)      |
|                 |                                    +------------------+
| order 1         |  history     (pi-chat-history)     | tasks   (3)      |
| width 0.2       |  prompt      (pi-chat-prompt)      |                  |
|                 |  attachments (pi-chat-attachments) |                  |
|                 |  width 0.55                        | width 0.2        |
+-----------------+------------------------------------+------------------+
     left column                 chat                      right column
```

- The chat column is three stacked panels. `history` is read-only; `prompt` grows
  between 5 and 15 rows; `attachments` exists only while images are pending.
- A side column exists only while at least one panel holds it. Closing a panel
  gives its width back to the chat column.
- **Column width belongs to the first panel in that column** (lowest `order`):
  sessions owns the left column, todo owns the right one. Below that first
  panel, the column's height is shared proportionally.
- `order` decides stacking, not position: `sessions_list = 1`, `todo = 2`,
  `tasks = 3`, `compaction = 4`. That is why the plan sits above the background
  tasks on the right.
- Side panels are windows on shared buffers with stable filetypes (`pi-sessions`,
  `pi-todo`, `pi-tasks`, `pi-compactions`), so user autocmds and per-buffer keys
  have a durable target.

### 2.3 Window furniture

- **Winbars (side).** History is titled `π`; the prompt is `prompt`, switching to
  `bash` while the prompt starts with `!` and to the attention styling while a
  blocking request is pending; attachments are `attached`. The history title also
  carries the git worktree badge and branch when the session lives in one.
  Titles are centred; the bar behind them is the window background, not a
  coloured strip.
- **Float borders.** One rounded border, one centred title per window. The same
  three titles, the same highlight family. `layout.float.border`, `dialog.border`
  and `diff_review.border` ship with the same value, so dialogs and π² windows
  never disagree about their edge.
- **Zen.** The backdrop is a full-screen float painted `PiZenBackdrop`; the prompt
  is a centred column painted `PiZen`, `height = full screen`, width from
  `zen.width`. Nothing else is visible.

---

## 3 · Side panels

### 3.1 One shell for the side panels

`:PiTodo`, `:PiTasks` and `:PiCompactions` are the same container, so the right
edge reads as one column rather than three private layouts.
`lua/pi/ui/panel_header.lua` owns the grammar. The sessions list reuses the row
grammar below (two-space indent, dot, name) but not the title shell: its name
lives in the float title, so its first row starts the list. The shell has a
fixed shape:

```
(blank)
  󰝖 Todo · 2/5 completed        ← title: 2-space indent, icon, name · metric
  ? help · q close              ← optional hint, same dim group
(blank)
  ✓ Fix the failing spec        ← rows, same 2-space indent
  ◐ Run the test suite
  ○ Update the changelog
```

- The whole header is `PiPanelTitle`: the comment colour, not bold. Chrome
  recedes; rows carry the emphasis.
- The metric is the panel's own: progress fraction, running/finished split, or
  record count. The grammatical frame `Name · metric` is shared.
- **Empty states are content, not chrome.** A panel with nothing to show keeps
  its title and renders a centred block: a headline (window text colour, no
  highlight), one quieter line explaining *why*, then the one key worth pressing
  after a blank line. The layout is owned by the shell; the copy is owned by the
  panel because the reason differs. Narrow panels degrade in that order —
  hint, then detail, then a bare headline — never by dropping the title or
  wrapping a centred line.

### 3.2 Sessions

Rows are a status dot, then the name:

- `●` live, `◌` dormant.
- Blink is a two-phase alternation with `PiSessionsListDotDim`: busy (yellow),
  done (green, finished while you were elsewhere), error (red). Compacting has
  its own phase, idle is steady comment-coloured, a dead process is steady red.
- The current tab's own dot is painted in the agent colour
  (`PiSessionsListCurrent`), not marked by a glyph: "you are here" is a
  position, not a state.
- Sub-sessions are indented rows under their parent; worktree groups get a
  header row (`󰙅 name · ~/path`) that separates rather than decorates.

### 3.3 Todo, tasks, compactions

- **Todo:** `✓` completed (green), `◐` the single in-progress item (warning
  hue), `○` pending (muted). The in-progress row is the only one allowed to draw
  the eye.
- **Tasks:** same dots as sessions — `●` running (info hue) with a spinner and a
  live clock, `◌` for every terminal state (ok / error / warn). Running first,
  then newest finished.
- **Compactions:** newest first; one row per compaction with reason, occupancy
  change, duration and cost. It ships as a float (100 × 22) because it is a
  record you consult, not a column you watch; `mode = "side"` docks it at
  `order = 4`.

---

## 4 · The conversation surface

### 4.1 Rhythm

- One blank line separates a block's own parts; an **extra** blank line separates
  turns (`turn_separator = true`). No rule, no dots, no heading glyph.
- A block never ends with two blank lines: the next block detects the trailing
  gap and adds none of its own.
- Streaming never grows a thinking block vertically, and a collapsed run (§4.3)
  never grows at all — its summary row is rewritten in place. Only prose appends
  rows while a turn runs.

### 4.2 User message

Default `user_message_align = "right"` — the message is a **box flush right**,
like a chat application, with the text left-aligned inside it:

```
                                    [icon]  Jul 24 2026, 21:41

                                    I need you to refactor the auth module
                                    to use JWT tokens instead of session
                                    cookies.
```

- The label is the box header: icon in `PiUserMessageLabel` (Title.fg, bold),
  timestamp in `PiMessageDateTime` (Comment.fg), then an optional steer or
  follow-up mark.
- Body text is `PiUserBody` (Title.fg) — the user's own hue — and is word-wrapped
  to the box. The box hugs its longest line, bounded by
  `user_message_max_width` (default `0.75` of the history text width, so prose
  lands near a comfortable measure) and floored by `user_message_min_width`
  (default `24`). A short message stays a short box; it does not stretch to the
  cap.
- One column of right margin guarantees the padding can never wrap into a phantom
  continuation line. Neovim cannot right-align a buffer line, so the padding is
  written into the buffer and re-rendered when the window width changes.
- `user_message_align = "left"` restores the flush-left form: the same label and
  a two-space indented body, with no box and no resize tracking.

### 4.3 Agent response

```
[icon]  Jul 24 2026, 21:41

I'll look at the auth module now. Let me read the current implementation
first.  · 12s · 58 tok/s
```

- Label in `PiAgentResponseLabel` (Function.fg, bold) plus the same muted
  timestamp. Body is `Normal.fg`, flush-left: the default foreground *is* the
  primary voice, so it needs no decoration.
- Completion is virtual text on the last prose line — `· 12s`, plus `· 58 tok/s`
  when a rate is measurable. A run under a second with nothing to measure adds
  nothing; aborted and errored turns paint the marker `PiAborted` / `PiError`
  instead of the muted colour.
- Assistant prose is the markdown layer: headings, bullets, fenced code and links
  are drawn by `render.engine` (`render-markdown` by default, `builtin` as the
  treesitter fallback). π² draws tables, labels and tool blocks itself either
  way.
- **One label per turn.** `assistant_render = "grouped"` (the default) draws the
  label once per turn — at the turn's first assistant block — and opens every
  later assistant message of the same turn as a label-less segment: the voice has
  not changed, so the eye is not asked to re-read a role it already knows.
  `assistant_render = "classic"` restores one label per assistant message and one
  block per event (the flat waterfall) — the escape hatch for reading a turn's
  machinery block by block.
- **A run is one row.** A maximal run of consecutive thinking/tool events between
  prose renders as a single summary row. A run spans assistant-message boundaries
  within a turn — consecutive assistant messages carrying only thinking and tool
  calls merge into one run — and replay/resume keeps that same maximal-run grouping
  instead of splitting at a message boundary. Multiple tool calls of one assistant
  message that run concurrently are members of the same run, in emission order,
  rather than separate runs:

  ```
  ▸ 4 steps · 2 bash, edit · 1 thought · 4s · 1 failed
     󰆍 bash  bun test tests/auth_spec.lua — rejects an expired token
    󰏫 edit  src/auth.ts  +4 -2
  ```

  Fold glyph in `PiToolBorder`, then the run's parts in `PiToolHeader`: `N steps`
  (thinking blocks + tool calls), the tool breakdown in
  first-appearance order with repeats counted (`2 reads, grep`), the thought count
  (`1 thought` / `2 thoughts`), the run's own wall time (`320ms` / `1.2s`) and
  `N failed`. A live run measures monotonic wall time from its first member's start
  to its last tool's end; a replayed run derives the same span from the session's
  recorded timestamps (assistant message start → last finished tool or assistant
  message end) rather than the replay clock. A run with no recorded timing — a
  legacy session record — omits the duration, just like a thinking/tool block
  without `durationMs`, and a sub-millisecond span is never rendered as `0ms`.
  An aborted turn's run also omits its wall time, keeping aborted rendering
  deterministic: `N failed`, the pinned failure rows and emission order, with no
  `…ms` duration. Expanded member tool blocks still show their own `Took …` from
  recorded `durationMs`. A part that would say nothing is omitted; no part is padded to make
  rows uniform. No new colours: the run row is a tool header that happens to count,
  not a fifth voice.
- **What can be acted on is pinned.** Under the summary, one row per failed call
  (`  <labels.tool_failure> <icon> <tool>  <input summary> — <why>`, single
  ` — ` without a detail; default failure glyph ``; a duplicate leading failure
  mark `✗`/`✘`/`✕`/`×`/configured label is stripped from the reason; `edit` /
  `write` details use the workspace-relative path; segmented highlight: glyph
  `PiToolError`, icon/name `PiToolHeader`, gaps/` — ` `PiToolStatus`, detail and
  reason `PiToolCall`) and a per-file ledger of successful `edit` / `write`
  calls (one row per distinct file: `PiToolHeader` icon/verbs, `PiToolCall` path
  and `+N -M` diffstat, optionally under a shared-directory header and capped by
  `assistant_files_max` with a `⋯ +N more files` row, both `PiToolStatus`). All
  pinned rows — failure rows, directory header, file rows and cap row — are
  single-line width-fitted to `max(20, history-width - 1)` display columns:
  paths middle-elide (directory header keeping its trailing `/`; file rows
  keeping icon/verbs and the right-hand diffstat), the failure reason has
  priority and middle-elides once while a long input detail is elided or dropped
  at narrow widths (below a 16-column / 30% share), and a window resize re-fits
  collapsed rows automatically without touching `<Tab>`, `gf` or copy state.
  Those are the rows a reader comes back for. A successful `read`, a passing
  `bash` and a thought are worth no row at all. When a failed member is expanded
  its block footer carries the same stripped reason as one width-fitted line
  (`   <reason>`, falling back to `error` / `rejected` / `aborted`; glyph
  `PiToolError`, reason `PiToolCall`, line background `PiToolBody`); classic mode
  and standalone breaker tools keep the old `   <status>` footer.
- **`<Tab>` on the summary row or a pinned row swaps in the original member
  blocks** — thinking one-liners, tool blocks with their own thresholds — and
  swaps back to the pinned view byte for byte. On an expanded run, `<Tab>` on a
  member row reaches that member's own toggle, so a bash block inside a run still
  folds on its own. Expanding restores each member block in emission order, and the
  expanded snapshot is coherent: live member updates and per-member `<Tab>` toggles
  survive collapse → re-expand losslessly. `pi.toggle_history_blocks()` does the same
  for every run at once; the copy key (`gy`) on a run copies the members' source,
  never the summary line.
- **A run's geometry is bounded to the run.** A late tool end or thinking end on a
  sealed run updates only that run's member rows — never consuming or deleting prose
  or user content rendered after the run, collapsed or expanded. This matches the
  rule that prose/user events seal a run; the fix guarantees trailing content is
  untouched.
- **Prose, `ask`, `todo_write`, direct bash and the turn end seal a run.** They
  are the events that end a stretch of machinery, so they render standalone. In
  grouped mode, an end event for an unknown `toolCallId` (its start was never seen)
  joins the open run — or opens a new run after prose or a sealed run — counts in the
  summary and expands to its own block with output, instead of becoming a standalone
  ghost row; breaker tools such as `ask` / `todo_write` stay standalone.
- **A collapsed run takes no live traffic.** Streaming thinking previews and
  partial tool output — including concurrent updates from parallel calls — are
  suppressed while the run is hidden, with each member's updates staying inside its
  own member block; the summary row is rewritten in place (steps, duration, failures)
  and the finished content is there the moment the run is expanded.

### 4.4 Thinking

A thinking block is **one line**, not a paragraph:

```
[icon] Thought for 4s  There are two windows named "nvim"; the wezterm one is active.
```

- While streaming, the header shows `Thinking…` with a rolling tail preview as
  end-of-line virtual text; when the turn moves on it freezes to
  `Thought for 4s` (or plain `Thought` on replay without timing).
- Header: `PiThinking` (Special.fg, italic). Preview: `PiThinkingPreview`
  (Comment.fg, italic). `<Tab>` expands the full text and collapses it again.
- Inside a run (§4.3) a thinking block is a **member**, not a neighbour: while the
  run is collapsed it costs one `· 1 thought` in the summary and no row of its
  own, and its one-line header appears only when the run is expanded. It stays one
  line there too — an expanded run restores the same skippable header.
- The distinct hue plus italic says "internal, skippable" without any structural
  marker. Hiding it entirely is `show_thinking = false` / `:PiToggleThinking`; the
  run's thought count still reports that the model thought, because it did.

### 4.5 Startup block

At the top of every conversation, π² opens with a welcome line (the agent
icon, one sentence, and the `@file` / `/command` affordances in their own
groups) and a one-line summary of what the session loaded. Expanded, it lists
`[Skills]`, `[Prompts]` and `[Extensions]` with source paths. The block is
`PiStartupDetail` (Comment.fg), with errors in `PiStartupError` and the expand
hint in `PiStartupHint`. It starts collapsed (`expand_startup_details = false`),
so the first screen is the conversation; `<Tab>` opens it.

### 4.6 Attachments

Pending images live in their own panel under the prompt, not in the prompt
text. Each row is `PiAttachmentIcon` (Comment.fg), `PiAttachmentFilename`
(Normal.fg), then the size in `PiAttachmentSize` (Comment.fg). A message that
carried images shows a muted `PiMessageAttachments` line under its body.

---

## 5 · Tool blocks

### 5.1 Header grammar

```
▾ 󰆍 bash  xdotool search --name "nvim"
  xdotool search --name "nvim"
  39845891
  48234500
```

- Fold glyph first (`▾` open, `▸` closed) in `PiToolBorder` — a UI control, so it
  recedes. Then the tool's own icon, then the name and a flattened input summary.
- Name and icon are `PiToolHeader` (Function.fg, bold); while the tool runs a
  spinner in `PiToolRunning` is appended to the header. The per-tool icon table
  (`TOOL_ICONS` in `lua/pi/ui/chat/tools.lua`) is not user-configurable;
  `labels.tool` is the fallback for tools without a dedicated glyph.
- Status and duration (`Took 1.2s`) render as header virtual text in
  `PiToolStatus` (Comment.fg, italic). On success the footer is a blank line —
  structure and breathing room, not a message; a failed tool puts its status on
  the footer in `PiToolError` (a failed member expanded inside a grouped run
  shows the failure reason instead, segmented with `PiToolError` glyph and
  `PiToolCall` reason on `PiToolBody`).

### 5.2 Body

- Two-column indent, painted with the shared `PiToolBody` background
  (CursorLine.bg when the terminal has an opaque background). The background runs
  from header to footer so a block reads as one container without a border.
- Input is `PiToolCall` — **normal text colour**: the call is the agent's action
  and the thing you are meant to read.
- Output is `PiToolOutput` — Comment.fg, **italic**. Italic is the lightest
  possible differentiation: regular means command, italic means echo.
- Collapsed payload becomes `+N lines` / `…N lines` in `PiToolCollapsed`
  (Comment.fg, italic). Thresholds are per renderer (`input_visible` /
  `output_visible`); `todo_write`, `edit` and `write` set `always_expanded` and
  never fold (§5.4).
- Inside a collapsed run (§4.3) a block has no rows of its own: failed calls keep
  one pinned line each, successful `edit` / `write` calls aggregate into one
  per-file ledger row, and everything else contributes only to the summary's
  counts. Pinned rows are width-fitted to the history column and re-fit on
  resize. Expanding the run restores each block with the thresholds above.
- ANSI SGR in tool output is converted to real highlights (`PiAnsi*`) at priority
  300, above `PiToolOutput`/`PiBashOutput` (200) and treesitter. Escape bytes
  never reach the buffer.

### 5.3 Inline tools

A tool with no payload worth a block stays on **one line**, at any size:

```
  󰈔 read  lua/pi/config.lua (42 lines)
```

Consecutive inline calls are grouped without blank lines, and a successful call
keeps its accent — the line is short, the status mark is gone, and there is
nothing to recede. A failed inline call repaints its icon and name with
`PiToolError` and appends the failure mark.

### 5.4 Diffs and code

`edit` and `write` render the change itself — the diff *is* the content the reader
came for — so those renderers set `always_expanded`: the diff is never collapsed,
never width-elided, and `<Tab>` has nothing to hide. (It used to be the opposite:
a collapsed block replaced the diff with a `…N lines` marker — the one part worth
reading. Inside a collapsed run the call is represented by its pinned `+N -M` row,
§4.3, and the full diff is one `<Tab>` away.) Added and removed
lines use `PiDiffAdd` / `PiDiffDelete` (linked to the colorscheme's diff groups),
line numbers are `PiDiffLineNr` (Comment.fg), and the `+` / `-` signs take a
semantic colour resolved from `diffAdded` / `GitSignsAdd` and their removal
counterparts, so a theme change flows through.

### 5.5 Exceptions that earn extra structure

- `todo_write` renders its checklist in the block and never collapses.
- Sub-agent tools render a tree of one-line children (`├─ ✓ name`) rather than
  nested payloads.
- `ask` renders question chips and answered rows (`PiAskHeader`, `PiAskOption`,
  `PiAskAnswer`, `PiAskCancelled`) because the block is a record of a decision.
- Direct bash (`!`) is not a tool call: it is a shell exchange, with
  `PiBashHeader` on the command and `PiBashOutput` on the result.

---

## 6 · Statusline

The statusline is the **bottom line of the prompt buffer**, pinned there by
padding virtual lines, so it sits directly under what you type and above the
editor's own statusline. It is composed in three groups:

```
63.9%/200k  󰵚  󰏗 37k        ⠋ Working… 12s        deepseek-flash@cpa · max
└──────────── left ────────┴──── center ────┴──────── right ────────┘
```

- **Left** carries session state: `context`, `attention`, `queue`, `compaction`.
- **Centre** carries the live turn: `spinner` — frame, status verb, elapsed time
  and a thinking suffix. It has priority; on a narrow window the left and right
  groups are truncated into what remains.
- **Right** carries identity: `model`, then `thinking` level, joined by a
  compact ` · ` separator as in `deepseek-flash@cpa · max`. Model and thinking
  icons are off by default; levels are full lowercase words coloured per level,
  and provider ambiguity is attached as `@<alias>` (or `@<alias>:<host>` for
  endpoint ambiguity).
- A component with nothing to say is skipped **together with its separator**, so
  the line never shows dangling gaps. Separators are ordinary strings in the
  layout list, which makes the spacing configurable with the same list.
- Every component is optional and reorderable; `tokens`, `cache` and `cost` are
  available without being shipped in the default layout.
- Transient notices use the centre instead of replacing the line: the
  `Press <Esc> again to abort` hint (`PiAbortHint`) and the `Aborted`
  confirmation (`PiAborted`). Context and cost colour through
  `PiStatusLineWarning` / `PiStatusLineError` at their configured thresholds.

The spinner belongs to the statusline, not to the history: there is no second
busy indicator floating over the conversation.

---

## 7 · Interstitials and exceptions

### 7.1 Compaction

```
────── 󰏗 compacted · 142k → 38k · threshold · 2.4s ──────
```

Centred and dash-delimited in `PiCompactionText` (Comment.fg, italic) — the only
centred element in the history, because it is an event between messages rather
than a message. `<Tab>` expands the summary; metadata rows are
`PiCompactionMeta` (dim italic), failure rows `PiCompactionWarn`. A collapsed
block still shows its hint (`PiCompactionHint`).

### 7.2 Errors: the one rail

```
▌ 󱚟 RPC connection lost: process exited unexpectedly
▌   at Rpc._on_close (rpc.lua:142)
```

`▌ ` in `PiErrorRail` (DiagnosticError.fg) is the only frame in the design.
Errors must break the flow, and colour on text alone can be missed while
scrolling. Error lines are hard-wrapped to the history width so every screen line
is a buffer line carrying the rail; a soft wrap would leave continuation lines
rail-less at column 0 and split the block apart.

Tool errors stay inside their block (`PiToolError`, red italic). System notices
use `PiSystemErrorIcon` and the same rail. Warnings and notes are one muted line
(`PiWarning`, `PiSystemNote`) — they inform without interrupting.

---

## 8 · Floats and dialogs

- **Geometry.** The shipped style is one rounded border and a centred title. A
  dialog's size is capped by `dialog.max_width` / `max_height` (`0.8` of the
  editor by default). A float never covers the editor edge to edge unless it is
  zen.
- **Ask.** The questionnaire is a float with a header line, option rows and
  chips for answered questions; the cursor marker (`> `) and the label share
  `PiAskOption`. State is carried by colour and glyph (`■` answered, `✓` in the
  history block, `⊘` cancelled), not by a second border.
- **Diff review.** Two panes, each with its own winbar: `CURRENT:` on the left
  (`PiDiffWinbarCurrent`) and `PROPOSED:` on the right
  (`PiDiffWinbarProposed`), the path after both, key hints in
  `PiDiffWinbarHint`. Review notes are a sign plus virtual text
  (`PiDiffReviewNote`), so the note lives on the line it talks about.
- **Session stats.** The `:PiSessionStats` dashboard uses `PiToolHeader` for its
  section headers, `Comment` for labels, and `PiStatsBar` for bars — it borrows
  the history's language instead of inventing a second one.

---

## 9 · Colour system

### 9.1 Derivation

All groups are computed from the active colorscheme at load time and defined with
`default = true`, so a user's own `Pi*` definition always wins. On `ColorScheme`
π² clears the groups it defined as defaults and rebuilds them, which is what lets
a theme switch repaint π² even on colorschemes that do not `:highlight clear`.
`VimEnter` runs the same pass. No π² highlight group hardcodes a colour; the only
literal palette is the xterm fallback in `lua/pi/ui/chat/ansi.lua`, used when a
16-colour SGR code has no matching theme group.

### 9.2 The palette

| Hue | Source | Applied to |
|-----|--------|------------|
| user | `Title.fg` | user icon, user body, history winbar title |
| agent | `Function.fg` | agent icon, tool header, spinner, command |
| thinking | `Special.fg` | thinking header and expanded body |
| error | `DiagnosticError.fg` | error icon, rail, tool error, error text |
| warning | `WarningMsg.fg` | abort hint, warn-level statusline, compaction failure |
| muted | `Comment.fg` | timestamps, tool body/output, fold glyphs, panel chrome |
| body | `Normal.fg` | agent prose, tool call input |

Three role hues plus two semantic hues. There is no fourth accent: if a new
element needs one, it is probably a role that should reuse an existing hue.

### 9.3 The rule

- **User text is coloured; agent text is not.** The user's message is quoted
  input, so it carries their hue. The agent's prose is the primary content, so it
  keeps the default foreground.
- **Tool input is normal, output is muted italic.** The command is the action;
  the result is an echo you consult.
- **Completion is silent, not recoloured.** A completed inline tool keeps its
  accent and loses its status mark; a successful block gets a blank footer; a
  finished turn's marker is muted.
- **One background, one purpose.** `PiToolBody` is the only painted container
  surface in the history, and it exists to bind a block together. Diff rows paint
  with your theme's own diff groups; panels reuse the float/normal background.

---

## 10 · Hierarchy

| Weight | Element | Treatment |
|--------|---------|-----------|
| LOUD | Error | `▌` rail + DiagnosticError |
| | Role labels | coloured foreground icon per voice |
| | Tool header | Function.fg bold + per-tool icon + spinner |
| MEDIUM | User body | Title.fg, right-flush box |
| | Agent prose | Normal.fg, flush-left |
| | Tool input | Normal.fg, indented |
| QUIET | Tool output | Comment.fg italic |
| | Thinking | Special.fg italic, one line |
| | Metadata | Comment.fg (timestamps, durations, sizes) |
| SILENT | Successful tool | blank footer, no status line |
| | Turn gap | one extra blank line |
| | Panel chrome | Comment.fg, not bold |

---

## 11 · Glyphs

- **Role labels:** `labels.user_message`, `agent_response`, `system_error` — one
  glyph per voice, tinted with that voice's hue.
- **Tools:** a per-tool Nerd Font icon from `TOOL_ICONS`; `labels.tool` for the
  unknown case. Tool status uses `labels.tool_success` / `tool_failure`.
- **State vocabulary:** `▾` / `▸` fold, `●` live, `◌` dormant or terminal, `✓`
  done, `◐` in progress, `○` pending, `⊘` cancelled, `■` answered. These marks
  are deliberately plain geometric shapes: they read at a glance and do not
  compete with the Nerd Font icons.
- **Changing the icon set** means editing `labels.*`; the tool table is part of
  the renderer, not configuration.

---

## 12 · Why these choices

| Decision | Reason |
|----------|--------|
| User box right-flush, text left-aligned | A chat application reads as two sides; the offset does the work of a "you" label without drawing one. The box cap keeps prose at a readable measure on a wide monitor. |
| Agent prose in `Normal.fg` | The default foreground is the identity. Colouring it would make the primary voice compete with the user's. |
| Thinking on one line | Reasoning is skippable by default. Growing it vertically would push the answer off screen for text you usually do not read. |
| A run collapses to one row | A turn's machinery is a process, not a result: `4 steps · 2 bash, edit · 1 thought` says what happened in one line, and the pinned failure and `edit` rows keep the only parts a reader can act on. |
| Tool output italic, not coloured | Italic shifts texture without adding a hue. The palette stays at three roles plus semantics. |
| No success footers | A tool that worked needs no announcement. Silence is the signal; the next block is the confirmation. |
| One error rail | Errors are the only event that must interrupt scanning. One rail, always the same, is the smallest structure that achieves it. |
| Dots instead of words for state | `●` / `◌` / `✓` / `◐` / `○` are recognised pre-attentively and cost one cell. Words belong in the metric, not in every row. |
| Panel titles dim, rows at normal weight | Chrome should not shout. The panel's content is the list; its name is a label you stop reading after the first minute. |
| Empty states explain themselves | "Nothing here" is not information. A panel says which case it is and what to press, in the same visual language as its rows. |
| Statusline in the prompt buffer | It belongs to the input surface: the state it reports (model, context, busy) is what you look at while composing the next message. |

---

## 13 · Where a visual change lands

| Change | File |
|--------|------|
| Layout geometry, column ownership, winbars, float stacking | `lua/pi/ui/chat/layout.lua`, `lua/pi/ui/chat/zen.lua` |
| Conversation rendering: user boxes, labels, thinking, compaction, errors | `lua/pi/ui/chat/history.lua`, `lua/pi/ui/chat/text.lua` |
| Tool blocks, fold thresholds, per-tool icons, diffs | `lua/pi/ui/chat/tools.lua` |
| Statusline components and truncation | `lua/pi/ui/chat/statusline.lua` |
| Side panel shell and empty states | `lua/pi/ui/panel_header.lua` plus the panel module |
| Colour derivation | `lua/pi/ui/highlights.lua` |
| Configurable metrics and glyphs | `lua/pi/config.lua` defaults |

After a user-visible change, update the matching page: [Interface](doc/ui.md) for
layout and screen behaviour, [Highlight groups](doc/highlight-groups.md) for a new
group, [Configuration](doc/configuration.md) for a new option. Run
`make docs-links` and `make check` before pushing.
