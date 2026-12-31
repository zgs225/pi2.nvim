# Health & debugging

When something misbehaves — the agent doesn't respond, a tool doesn't render correctly, an extension event doesn't arrive — pi2.nvim gives you a few places to look.

## `:checkhealth pi`

The health check verifies:

- **Neovim version** — 0.10 or newer.
- **The `pi` executable** (from `cli.bin`, defaults to `"pi"`) exists and is in `$PATH`, and its version against the plugin's tracked range:
    - minimum supported: `0.65.2`
    - last validated: `1.1.0`
    - older versions are a hard error; newer versions are reported as unvalidated (warning), not hard-failed.
- **Vision fallback version floor** — when `vision.model` is configured, the check also verifies the pi version against the vision fallback minimum (`0.81.0`): older versions are a hard error, matching versions report OK, and an undetectable pi version is a warning. The floor exists because the bundled vision extension needs `ctx.sessionManager.buildContextEntries()` (pi 0.80.4+) and a public `ModelRegistry.getProvider()` (pi 0.81.0+); 0.81–0.83.x runs through the `provider.streamSimple()` fallback path (validated on 0.83.0), 0.84.0+ uses `ModelRegistry.complete()`. On pi versions below the floor a configured `vision.model` does not crash anything — every image submission fast-fails with a `[pi-vision] …` error notification and the prompt text/attachments are restored. Unset `vision.model` to silence the error without upgrading.
- **Auto-title version floor** — when `title.enabled` is on, the check also verifies the pi version against the auto-title minimum (`0.44.0`) and that the bundled extension (`extensions/title.ts`) is present. Below the floor (or with the file missing) sessions simply stay unnamed and keep the first-message fallback — no crash. The floor is the **draft** phase only: the settle-time refinement additionally needs the `agent_settled` event (pi 0.80.4+), and on anything older it never fires, so sessions keep their draft title instead of getting a second one. Set `title.enabled = false` to silence the error without upgrading.
- **Model-scope bridge check** — always-on: verifies that `extensions/scoped-models.ts` is present (warning if missing) and that the pi version satisfies the bridge minimum (`0.83.0`). Below the floor the bridge stays silent — pi's `--models` / `enabledModels` scope is still honored by `:PiCycleModel` via the backend, but `:PiSelectModel` cannot mirror it and falls back to the configured `models` subset or all models. This severity is a warning rather than an error because without backend scoping the layer is inert anyway; upgrading pi clears it.
- **Background bash tasks check** — always-on: verifies that `extensions/bg-tasks.ts` is present (warning if missing) and that the pi version satisfies the background-tasks minimum (`0.85.1` — the version its package-root re-exports are verified against). Below the floor the extension fails to load and pi logs the error: sessions keep stock bash (no `run_in_background`, no `deadline_ms` check-in, no `wait_task` / `stop_task` / `list_tasks` / `task_input`, `&` prefix inert, no advisory lifetime note), `:PiTasks` stays empty — no crash. Upgrade pi to clear it.
- **Compaction extension check** — when `compaction.extension.enabled` is on (the default): verifies that `extensions/compaction.ts` is present (warning if missing) and that the pi version satisfies the compaction minimum (`1.6.0` — the shapes its cleaner/checkpoint/state layers use). Below the floor the extension fails to load and pi logs the error: compaction keeps pi's stock behaviour (no bounded file lists, no checkpoint, no `[pi2 state]` snapshot), `:PiCompactions` still shows the live numbers but no `󰏗pi2` marker — no crash. It also prints the resolved layers (`cleaner on (read≤50, modified≤100) · checkpoint off · state on · prune off`), the global pi compaction settings (`reserveTokens` / `keepRecentTokens` / `enabled`) and warns on an invalid value, names the checkpoint model when one is pinned, and reports the runtime file the extension reads (`PI_NVIM_COMPACTION_FILE`). A statusline `context` suffix of `· keep ≥ budget` or `· ?` is explained by the same section.
- **Progress-update check** — always-on: verifies that `extensions/progress-updates.ts` is present (warning if missing) and that the pi version satisfies the progress-update minimum (`0.87.0` — the `context_with_system` hook its transient reminders use). Below the floor the reminder hook never fires (no crash; long runs stay one collapsed group until the final answer), and the L1 static guideline still applies when `systemPromptOptions` is supported. The extension has no config: there is nothing to turn off and the thresholds are fixed constants. Upgrade pi to clear it.
- **Ask check** — when `ask.enabled` is on (the default), verifies that the bundled extension (`extensions/ask.ts`) is present and that its runtime config file was written (`PI_NVIM_ASK_FILE`). The runtime file carries the live `ask.*` options; if it is missing, the extension has never seen a configured value and runs on its defaults (the tool still works). A third line compares the pi version against the ask floor (`1.6.0`): the blocking `ctx.ui.select` host call plus its `signal`/`timeout` options are what the float relies on. Below the floor every question degrades to a plain `vim.ui.select` per question instead of the ask float — the answer still reaches the model, so this is a warning, not an error.
- **Goal extension check** — when `goal.enabled` is on (the default), verifies that `extensions/goal.ts` is present (warning if missing) and that the pi version satisfies the goal minimum (`1.10.0` — `agent_settled`, `modelRegistry.complete` and `appendUsage` are what the extension uses). Below the floor the extension fails to load and pi logs the error: `/goal` and the Goal panel are unavailable, with no crash. When `goal.enabled = false` it reports `bundled goal extension disabled (goal.enabled = false)`.
- **Treesitter parsers** — `markdown` and `markdown_inline` (info-only; chat highlighting is limited without them).
- **Optional plugins** — `img-clip.nvim` (clipboard image paste), `render-markdown.nvim` (warned when it's the configured engine but missing), `blink.cmp` (info-only).
- **The bundled tree extension** — `extensions/tree.ts` exists when `tree.enabled` is on (`:PiTree` depends on it).
- **Image compression tools** — when `prompt.image_compress` is enabled, at least one of `sips` / `magick` / `ffmpeg` is found (warns if you pinned a specific `tool` that's missing).
- **Three-column layout** — `layout.side.full_tab` holds a supported value (`never` / `auto` / `always`), the side columns leave the chat column at least 40 columns at the current editor width (the warning names the width and the knobs: `sessions_list.width` / `tasks_panel.width` / `todo.panel.width`), `layout.side.position = "bottom"` is reported as unsupported (the chat column opens on the right instead), and a panel configured as `top`/`bottom` is reported when the tab is taken over (it moves into the left column then).

Run it any time you suspect something is off with the install:

```vim
:checkhealth pi
```

If the executable isn't found, either install pi or set `cli = { bin = "/absolute/path/to/pi" }` in `setup()`.

## RPC debug logging

pi2.nvim communicates with the backend over a JSONL RPC protocol on the pi process's stdin/stdout. When that conversation goes wrong, the best diagnostic is a transcript of the protocol traffic.

There are two ways to enable it:

- **Statically**, from the start of every session: `debug = true` in `setup()`.
- **At runtime**, toggled on/off without restarting anything: `:PiToggleDebug` / `pi.toggle_debug()`. This override is in-memory only and lasts for the current Neovim session; restart clears it back to whatever `setup()` said.

Logs are written to:

```
<stdpath("log")>/pi/<cwd-slug>/rpc.log
```

where `<cwd-slug>` is the current working directory with `/` replaced by `--`. On a typical Linux setup that's something like `~/.local/state/nvim/log/pi/home--you--Dev--myproject/rpc.log`. The log is **reset** every time debug is enabled, so each session starts with a clean transcript.

The log contains every RPC command pi2.nvim sends and every event it receives, including any unhandled event types (useful when the pi protocol evolves and pi2.nvim hasn't caught up yet). Tailing the file in another terminal while reproducing the bug is usually the fastest way to pinpoint where things diverge:

```sh
tail -f ~/.local/state/nvim/log/pi/*/rpc.log
```

When filing an issue, attaching the relevant section of `rpc.log` is by far the most useful thing you can include.

## The first open is slow

pi2.nvim loads on first use, so the first `<leader>ap` (`:Pi`, `pi.toggle()`, …) also reconciles sub-session state. Two different costs used to hide behind one number, and only one of them is still on that keypress:

- **The status rebuild of workspaces you are not looking at** now runs in the background. `pi.setup()` rebuilds only the scopes a tab can show — Neovim's cwd and every live session's workspace — and schedules the disk backstop (one manifest per workspace ever used) on a chunked timer (≤8 ms of work per tick, its workspace list read in `fs_readdir` batches, cancelled at exit). On the author's tree that moved the first `<leader>ap` from 0.6–0.9 s to ~60–200 ms; an undocumented 10 k-workspace scan is what the seconds were. Statuses of *other* workspaces can trail by the sweep length (~2 s on 10 k manifests) — nothing is lost, a row is simply reconciled on this start instead of before the first frame.
- **The backend's own boot.** `pi --mode rpc` takes 1.3–2.8 s from exec to its first reply (bun startup ~750–900 ms, pi core ~200 ms, the bundled extensions ~550–820 ms) while the chat UI is interactive in ~110–150 ms. `startup.prewarm` (default `"vim_enter"`) spawns that process right after startup so the first session in the same tab/cwd adopts it; the boot then overlaps whatever you were reading instead of your keypress. A session that needs a purpose-built process (a worktree, `--fork`, a sub-agent tool allowlist) still cold-starts by design, and with the lazy `keys` install the **first** open always cold-starts, because the plugin is not loaded before the key — use `event = "VeryLazy"` if you want that first open warm too.

Costs that remain expected:

- **The first start after upgrading** re-infers every recorded child once, because the previous build left no mtime stamp to short-circuit on — roughly a millisecond per sub-session row, in the background sweep now, and only once.
- **A large history tree costs more.** `ls ~/.pi/agent/sessions | wc -l` counts workspaces — one per project *and* one per git worktree. Abandoned ones still cost the sweep a stat each; deleting a `--…--` directory you no longer need removes that project's session history, sub-session metadata included. Leftovers from old test runs (`--tmp-nvim.*--`) are pure noise and safe to delete.

Measure, don't guess: `make bench` runs the first open 5 times under your real config and prints per-phase min/median/max (`prompt` = keypress → prompt focused, `ready` = keypress → the backend reported its state, plus setup/rebuild/spawn/chat and the RPC round trips). Pushing the first open back into the seconds range is a bug: the budget is an iron rule (`AGENTS.md` → *Startup cost is a hard budget*), and `tests/startup_budget_spec.lua`, `tests/subsessions_rebuild_spec.lua`, `tests/subsessions_read_spec.lua` and `tests/prewarm_spec.lua` pin it.

## Slow :PiResume listings

`:PiResume` draws its rows from cached metadata plus each session header before parsing full transcripts, so rows showing a `…` placeholder are still loading. The cache is one JSON file per sessions directory under `stdpath("cache")/pi/session-history` (`~/.cache/nvim/pi/session-history` on a default Linux setup), validated against each transcript's mtime, size and ctime; a warm listing only stats the files and decodes the cache, while a changed transcript is re-parsed once and its entry updated. The same file also caches the manifest-derived child-session id set, validated against the `.pi2-subsessions.json` stat fingerprint, so warm listings skip decoding the manifest and a changed manifest is re-read once.

The cache is a rebuildable optimization and **safe to delete** (clearing the Neovim cache clears it too): the next `:PiResume` parses each transcript once and re-derives the manifest's child set to rebuild it (the transcripts themselves are never modified), and a changed or new transcript is reparsed on the next listing. Cache writes are atomic and best effort — a corrupt, wrong-version, unreadable or unwritable cache file is ignored and the listing falls back to the full scan, so a damaged cache can never hide a session or fail the picker.

## Streaming makes the editor crawl

A long session streams its answer and the whole editor slows to a crawl — typing lags, scrolling
stutters — while the machine itself is idle and the `pi` process is not the busy one. It is worse
the bigger the history buffer is, and it stops as soon as the run finishes.

Cause: a treesitter highlighter attached to the history buffer whose markdown query carries
`conceal_lines`. Neovim re-parses every *visible* row on each redraw for that decoration and wipes
its memo on every buffer change, so each streamed flush re-parses the lot — a couple of hundred
milliseconds per flush on a large session, all on the main thread. That is Neovim-side work, not
render-markdown's.

What π² does about it: with `render.engine = "render-markdown"` it takes ownership of the history
buffer's treesitter highlighter and hands it a copy of the language's highlight query with the
`conceal_lines` directive removed, then re-checks after every buffer change (a `FileType` hook or a
restart can bring an armed highlighter back). Nothing visible changes — render-markdown's code-block
folding comes from its own marks, not from that pass. This uses only documented API
(`vim.treesitter.highlighter.new`'s `queries` option), so a Neovim that renames its internals cannot
silently turn it back into a slow editor.

To check, run this inside the history buffer:

```vim
:lua =require('vim.treesitter.highlighter').active[vim.api.nvim_get_current_buf()]:get_query('markdown'):query().has_conceal_line
```

`false` means the pass is off and something else is slow. `true` means the highlighter on this
buffer is still the stock one — π² did not take it over (only the `render-markdown` engine does), or
something replaced it after the last buffer change ([#137](https://git.yuez.me/yuez/pi2.nvim/issues/137),
[#148](https://git.yuez.me/yuez/pi2.nvim/issues/148)).

## Sub-agent wait stuck after children finish

`wait_subagents` / `dispatch_subagents({ wait = true })` blocks the parent pi process on a host `select` until Neovim replies with `extension_ui_response`. The tunneled sub-agent tools forward the tool `AbortSignal` to that select, so `:PiAbort` interrupts a pending wait immediately instead of hanging until `subagent.batch_timeout_ms`. If a reply is dropped (encode/send failure), the parent may still stay busy even though the child row looks idle and `.pi2-sub-batches.json` already says `completed` — abort the parent (`:PiAbort`) and retry the wait. With `debug = true` or `:PiToggleDebug`, `rpc.log` should show the `extension_ui_response` (or `Failed to encode RPC command` / `Failed to send RPC command`).

## Sub-agent failed: quota, auth or network error

When a child's model call is rejected — exhausted quota, invalid API key, rate limit, dead network — the run ends with an assistant turn carrying `stopReason: "error"` and the reason in `errorMessage`, and no content. pi2.nvim reports that as a **failure**, not as an empty success:

- The batch item comes back `status = "failed"` with the provider message in `error` (e.g. `429: {"message":"You exceeded your current quota…","type":"insufficient_quota"}`), and the batch status is `failed`, or `partial` when siblings finished.
- `list_subagents` shows `status = "failed"` plus `error`, and `read_subagent` renders the failed turn as `[n] assistant: [] (error: …)`.
- A user-spawned child injects `[Sub-session "x" failed] …` / `[子会话「x」失败] …` into the parent chat.

Nothing is broken and nothing needs closing: the child process stays alive and reusable. Fix the cause (top up the quota, `/login` or set the provider key) and reuse the child with `dispatch_subagents({ items = { { target = "<id>", message = "…" } } })`, or dispatch again with a different `model`. The same report appears when the prompt itself is rejected (`failed to send task to sub-session: No API key found for …`) and when the child process dies unexpectedly (`sub-agent process exited`).

## The model still greps through bash

The [search-tools extension](extensions.md#bundled-search-tools-extension-extensionssearch-toolsts) steers the model from `bash` to the dedicated `grep` / `find` / `ls` / `read` tools by rewriting the prompt pi assembles for each run. When the model keeps shelling out to `rg`/`grep`/`find`, check these three things first:

1. **Is the extension loaded?** `search_tools.enabled` must not be `false` (it defaults to `true`). The value is read when the RPC process is spawned (`lua/pi/cli.lua`), so flip it and start a new session — an already-running session keeps whatever it was started with. The config option is the only switch: `cli.args` containing `--no-extensions` does **not** disable this extension, because pi still loads the explicit `--extension` paths pi2.nvim passes. If pi could not load the file, it prints `Failed to load extension …` to the RPC process's stderr — that line is the other thing to look for.
2. **Do the tools actually exist in this session?** The extension writes a guideline only for a tool that is currently **active** (`pi.getActiveTools()`). If `grep` / `find` / `ls` are excluded — by pi's own `defaultTools` setting, by `--tools`/`--exclude-tools` in `cli.args`, or (most often) by a sub-agent `tools` allowlist — the model is correctly never told to use them, and bash keeps being the only way to search. That is the intended behaviour, not a failure.
3. **Is a sub-agent's allowlist the culprit?** Children inherit nothing: a `dispatch_subagents` item's `tools` array **replaces** the child's entire tool selection. A scout dispatched with `tools = { "read", "bash" }` gets no `grep`, no `find`, and no steering. Add them to the list ([Constraining a child's tools](sessions.md#constraining-a-childs-tools)).

To see the rewritten prompt with your own eyes, export the session: `pi --export <session.jsonl> out.html` renders its first system message as **System Prompt** + **Available Tools**, where the bash entry reads `Execute shell commands (build, test, git, network, pipelines)` when the extension is active and the old `Execute bash commands (ls, grep, find, etc.)` when it is not. For the byte-level proof, `make e2e-search-tools` drives a real `pi --mode rpc` against a fake provider and asserts both the request body the model receives and the system message persisted in the session JSONL, with a negative control run without the extension.

Expectations, so this is not chased as a bug: **steering is a hint layer, not a hard constraint**. The prompt gains a mapping table and a guideline; nothing stops the model from typing `rg -n` into bash, and a model falling back to the shell occasionally is normal — especially for a search whose shape the dedicated tools express badly (a pipeline, a count per directory, a one-off awk). The only hard constraints are a sub-agent `tools` allowlist or `--exclude-tools bash`, and both cost the shell entirely.

Finally, the extension lives in the **RPC** process pi2.nvim spawns: a CLI session (`pi`, `pi -p "…"`) has no steering at all. There the escape hatch is pi's own `pi --append-system-prompt "<text or file>"` (repeatable, see `pi --help`) — pi2.nvim does not add it for you.

## The mention label does not appear

The prompt's `@mention` labels are drawn only where conceal is really in effect, and that takes **two** conditions: `conceallevel >= 2` in the window that shows the prompt (the path bytes are concealed so the glyph and the compact label can sit inline in their cells, and at `conceallevel = 0` π draws no label at all rather than read the path out twice), and — on the **cursor line only**, since `'concealcursor'` never affects any other line — the current mode's letter in `'concealcursor'`. Without the letter, Vim keeps the cursor line unconcealed, so a label there would print the mention twice; the label is dropped instead. Insert is covered by `i`, which is why π ships `nvic`. π sets both options on every chat window it opens (`conceallevel = 2` and `concealcursor = "nvic"` in `lua/pi/ui/chat/layout.lua`; the zen overlay sets the same pair), so the usual cause is an autocmd of your own — a `FileType pi-chat-prompt` or `WinEnter` handler that sets `conceallevel=0` or empties `concealcursor` — or a colourscheme or `vim.opt` change the window inherited. A mention the cursor is inside also keeps its real path so you can edit it, and the cursor sitting in a `#L12-20` suffix counts as inside. Nothing else is lost while a label is off: the mention keeps its highlight, still expands to `[file: …]` on send, and the buffer text, a yank and the sent message carry the real path either way. Set those windows back to `conceallevel = 2` and `concealcursor = "nvic"` and the labels return on the next decoration pass. See [Mentions](usage.md#mentions) and [Configuration](configuration.md).

## Terminal status shows nothing

π² reports its state with OSC 7501 ([Terminal status](attention.md#terminal-status-osc-7501)) and never probes the terminal: a terminal that does not implement the sequence ignores the report, so nothing is the expected result there. If your terminal should show it:

- Check `terminal_status.enabled` (default `true`) — `false` turns the whole feature off — and remember the record is edge-triggered: a state that never changes is not re-sent.
- In tmux, `@pi_status` / `@pi_kind` / `@pi_msg` are pane options, so a statusline reads `#{@pi_status}`; tmux 3.9+ exposes the parsed report as `#{pane_program_state}` instead. Passthrough to the **outer** terminal (tmux ≤ 3.8, which drops the raw OSC) needs `set -g allow-passthrough on`.
- In WezTerm, nothing appears without a `user-var-changed` hook — see the snippet in [Terminal status](attention.md#terminal-status-osc-7501); the values arrive base64-decoded.
- Inside a Neovim `:terminal` (`$NVIM` / `$VIM_TERMINAL`), the DCS passthrough wrapper is skipped on purpose (it would show as literal garbage in libvterm); the raw report is still sent to the tmux around it.

## Concurrent tool calls

pi's backend executes the tool calls of a **single assistant message in parallel** by default
(`toolExecution = "parallel"` since pi 0.58.0): one assistant message carrying N tool calls runs
them at the same time, not one after another. This is backend-owned — the plugin adds no scheduler,
concurrency cap or "fake sequential" mode — and **pi 1.9.0 exposes no RPC command, `settings.json`
key, environment variable or CLI flag to disable parallel tool execution**. If you need it off, that
is an upstream pi feature request. The screen side is documented in [Interface → Tool blocks](ui.md#tool-blocks):
blocks stay in emission order, each running call has its own spinner, and output stays inside its
own block. In the default grouped layout those parallel calls join one run in emission order — the
summary row counts them, collapsed pinned rows put failures first and aggregate successful
`edit` / `write` calls into one ledger row per file (not one row per call) — every pinned row is a
single line width-fitted to the history column, re-fitting on resize — expanding restores each
call's own block (a failed member's footer carries its failure reason), and a late end event on a
run member never disturbs content after the run, while an aborted run shows an explicit `aborted`
marker in place of its wall-time duration.
`make e2e-parallel-tools` is the real-backend proof: one assistant message with two
bash calls shows plain overlap (two starts before any end, ends in completion order), and a second
scenario has both calls stream interleaved `tool_execution_update` events with each block's live
and final rows staying in its own range. The busy statusline's `· N tools` suffix (shown only while
two or more tools run) is pushed as soon as the running count changes rather than waiting for the
next spinner tick.

A batch is downgraded to **fully sequential** by pi when any call in it names a tool that declares
`executionMode: "sequential"`. In this plugin that is the `ask` tool and the background-task
`wait_task` / `stop_task` tools — they block on a user dialog or mutate the shared task table, so
serialising them is deliberate. A turn that mixes one of those with other tools therefore runs
every call in source order; that is expected, not a regression.

Extension dialogs and the diff review are single-slot under concurrency: at most one blocking
foreground dialog is open in Neovim at a time. Requests that arrive while one is open — for example
two subagent `select`s from parallel `dispatch_subagents` calls — queue one at a time and
auto-advance as the current one is answered, closed, cancelled or times out. Aborting the run
(`:PiAbort`, double-`<Esc>`), an aborted settle, or the process exiting silently closes the dialog
that session is showing (no answer or response sent, not minimized back into the queue), cancels
its queued extension dialogs with a `cancelled: true` response (so the backend does not stay parked
in `ctx.ui.*`), drops its in-flight tool bookkeeping, and frees the foreground slot so another
session's queued request can open. A dialog backed by a third-party `vim.ui.select` picker cannot
be force-dismissed visually — a later answer is ignored — while the built-in ask float, input
dialogs and diff review close immediately. A minimized `ask` (`q`) frees the slot without popping
a different dialog; it stays queued until `:PiAttention`.

On the plugin side, quickfix ownership follows emission order **globally** — one Neovim quickfix
list, sequence shared across sessions and tabs, so an earlier-emitted search call finishing late
(even from another tab) does not overwrite a later-emitted call's list — same-tick file reload
notifications coalesce into one, and the todo mirror follows the latest-emitted `todo_write` call;
see [Quickfix](usage.md#quickfix), [Buffer reload](usage.md#buffer-reload) and [Todo list](usage.md#todo-list).

## Process lifecycle

Each π session owns an underlying `pi --mode rpc` subprocess. One tab = one session = one process. The lifecycle is:

- **Spawned** lazily, the first time you open the chat in a tab (via `:Pi`, `:PiNewTab`, `:PiContinue`, `:PiResume`, `pi.toggle()`, etc.). There is no background daemon; nothing runs until you ask for it.
- **Alive** until explicitly stopped or Neovim exits. Hiding the chat (`:PiToggleChat`) or switching away from the tab does **not** stop the process — the session keeps running in the background, and any queued [attention](attention.md) requests keep being tracked.
- **Detached** on `TabClosed` for the owning tab: pi2.nvim only unbinds the session from the closed tab — it does **not** shut the process down; the `pi --mode rpc` process keeps running in the background and stays available for re-attachment. The process is **torn down** only by an explicit `:PiStop` / `pi.stop()` for that session, or on `VimLeavePre`, where every remaining RPC process is stopped at once when Neovim exits.
- **Stopped explicitly** via `:PiStop` / `pi.stop()` — while the tab is viewing a sub-session, it returns to the parent view first (rebuilding the parent's history asynchronously) and stops only that child; the parent process and its chat keep running. Otherwise it kills the RPC process for the current tab's session immediately and closes the chat windows. Use this when you want to reclaim resources without closing the tab, or to force a clean restart (a subsequent `:Pi` will spawn a fresh process).
- **Aborted** via `:PiAbort` / `pi.abort()` — cancels whatever the agent is currently doing mid-turn but keeps the session and process alive, so you can immediately send a new prompt. On a parent session the abort also cascades to its sub-sessions, and the processes of children that already received their task stay alive and reusable (a child still spawning is reclaimed); inside a child view only that child is interrupted, never the parent. Different from `:PiStop`: abort stops the _agent_, stop kills the _process_.

## The command line grew and the workspace shrank

The bottom rows of one π² tab turned into empty command line — the command line grew from 0 to a dozen or more rows (16 / 21 / 30 measured), the chat and its columns shrank by exactly that much, and every other tab kept a zero-height command line. The rows did not come back on their own: the growth returned more than once in the same session, and only `:set cmdheight=0` handed the bottom of the tab back — the height is a Neovim option, not a layout that a later pass would recompute.

Cause: `nvim_win_set_height()` on a window that is the **top-level frame of a tab** — a single-window tab, or the sole window of a side column — cannot resize it. The rows the window is asked to give up become `'cmdheight'` (`frame_setheight()` → `frame_new_height(..., set_ch = true)`), and Neovim's `command_height()` pins that value in an internal `min_set_ch`, so it can only grow. `'cmdheight'` is global **and** local to a tabpage, which is why the growth lands on the current tab even when the resized window belongs to another one.

π² now routes every window-size request through one guarded helper (`lua/pi/ui/frames.lua`): it records the tab's effective `'cmdheight'` before the call and restores that value right after, which also resets the pin — and the value a tab created afterwards inherits. The rows Neovim stole come back and only the command line is affected: when the resized window has a sibling the requested size still lands (`split`, `set_height(5)` → 5 rows, `'cmdheight'` 0), and when it is the tab's sole window the rows go straight back to that window, so the request is a safe no-op there rather than a squeezed layout.

First aid for a session that is already broken (an older version, or a value pinned before you updated): `:set cmdheight=0` resets that tab's value and the pin. The option is tab-local, so a second broken tab needs the same command there, or a restart.

## An empty column appeared between the chat and a side panel

Resuming a session that runs in **another directory** — a `:PiResume` row from a worktree (or any row recorded in a different cwd), `:PiContinue` into one — used to leave a narrow, empty window wedged between the chat column and a side panel, and the tab silently stopped being the agent's own (the chat kept `layout.side.width` and the code view never came back).

A backend process cannot change cwd mid-flight, so such a resume **restarts** it: the chat is torn down and rebuilt in the same tab. The teardown (`pi.ui.workspace.release_chat`) hands the borrowed tab window back with your buffer, but the π side panels stay open, so the tab now has several windows. The takeover decision (`pi.ui.workspace.plan`) counted them and concluded "a tab with several windows — use the split layout", which kept the handed-back window as that stray column.

Ownership is now a property of the tab: once the agent took a tab over, the recorded window is taken over again by the next chat in that tab as long as it is the tab's only **non-panel** window (opening your own second window hands the tab back for good). `tests/workspace_spec.lua` pins both halves. If you are on an older version, the tab recovers by closing the stray window once (or `:PiStop` then `:PiNewTab`); the layout is remembered per tab, so a restart is only needed for the pre-fix code.

## Loop rounds and loop history

- **A loop's task card is missing or only one notice line appears.** Chat task cards and the
  round ledger cover **fresh-context** loops (`context=fresh` / `loop.context = "fresh"`); a
  `reuse` loop runs its turns in the session conversation itself and renders as a tagged user
  message (`PiLoopMessageLabel`), not a card. A card is rebuilt only from events recorded in this
  version — older manifests or transcripts are not backfilled into the ledger.
- **The Loop Console says `history truncated` or rounds are missing.** Ledger reads fold only the
  last 4 MiB of the journal and cap at 200 rounds per loop / 500 events per session; the console
  shows how many dropped (`N round(s), M event(s) dropped`). Nothing is secretly recovered or
  backfilled from the session files. `pi.loop_history()` exposes `truncated.bytes` / `.rounds` /
  `.events` and the dropped counts.
- **A loop or round shows `interrupted` instead of `running`.** A ledger round still marked
  `running` has no live owner (the editor closed mid-round, or the loop is history-only/closed), so
  the projection marks it `interrupted`; stopped fresh loops whose round still runs in the
  background read `stopped — round continues in background` until it settles.
- **A loop round opens read-only and `<CR>` in the viewer only notifies.** That is deliberate:
  `loop_round` transcripts are read-only records, never revived, spawned, promoted or counted as
  sub-agents; open them from the Loop Console, the Loops panel's `o`, a loop row's `o`/`p` in
  `:PiSessions`, or `pi.loop_rounds` / `pi.loop_history`. `loop.keep_rounds` trims only the
  session-tree manifest rows — the ledger descriptor keeps the round openable.
- **A fresh loop's parent session is named `Loop: …` even with AI titles off.** That is the
  deterministic fallback written from the loop prompt (so the parent is never `(unnamed)`); AI
  titles (`title.enabled = true`) may refine it, and your own rename always wins.

## What to check when something's wrong

A rough triage checklist for common symptoms:

| Symptom | First thing to check |
| --- | --- |
| `:Pi` does nothing / reports no executable | `:checkhealth pi` — is `bin` resolvable? |
| Chat opens but never gets a response | Enable debug logging and watch `rpc.log` — are commands going out? Are events coming back? |
| Diff review doesn't open on edit/write | Is a permission extension loaded? See [Diff review](diff-review.md). |
| Extension UI request ignored | Check the extension's `widgetKey` / method — is it something pi2.nvim knows how to route? See [Extensions](extensions.md). |
| The model asked a question but nothing appeared / the ask float vanished | It is an [attention request](attention.md#immediate-vs-queued): switch to its tab (a queued `ask` opens there on its own) or `:PiAttention` opens the oldest queued one. A float closed with `:q` or `<C-w>c` returns to that queue instead of cancelling. See [The ask tool](ask.md). |
| Slash command not highlighted | The command cache may not be populated yet (fetched on first chat open, refreshed every 30 seconds). |
| Session doesn't continue with `:PiContinue` | Are you in the same cwd as when the session was started? Sessions are cwd-scoped — a [worktree session](worktrees.md#what-a-worktree-session-is) keeps its sessions in its own directory, and `:PiContinue` lists sessions for Neovim's cwd only. `:PiResume` is the broader entry point: it lists the current cwd plus every linked worktree of the repository. See [Sessions](sessions.md). |
| Worktree session closed but the checkout is still on disk | That is deliberate: a worktree is released only when it is clean and has no commits beyond its base commit. The notification names the path — inspect it, `pi.worktree_apply` / `pi.worktree_ship` it, or `pi.worktree_remove` it. See [Worktrees](worktrees.md#cleanup-when-a-session-closes). A **borrowed** sub-session checkout (`worktree = { path }`, or a `create` that adopted an existing name) is never released at all; an **owned** child checkout follows the same clean-only rule. |
| `dispatch_subagents` fails with `worktree.path …` | The borrow form is a reference to an existing linked worktree, not a create request: the path must be absolute, exist, be a linked checkout (not the main checkout) and belong to the parent's repository. The resolved root is used even if you pass a subdirectory or symlink. Prepare the checkout with `git worktree add` or `N` in `:PiSessions`, or use the other form — `worktree = { create = true }` / `{ create = { base, name } }` — then retry; nothing was spawned. See [Worktrees → Sub-sessions](worktrees.md#sub-sessions). |
| A revived sub-session fails because its worktree is gone | Only an **owned** checkout (one a `worktree.create` spawn made) is recreated — in place, at the recorded base commit, retried at `HEAD`, and only then replaced by the parent's workspace plus a warning. An **assigned/adopted** checkout is borrowed and never recreated: a revive revalidates the recorded path and fails closed instead of running the child in the parent's cwd. Recreate or attach that checkout at the same path, or dispatch a new child without `worktree`. |
| A finished sub-session left a `.worktrees/<name>` checkout behind | The checkout was **owned** and had work in it (uncommitted changes or commits of its own), so it was kept instead of released. Inspect it, `pi.worktree_apply` it into the main checkout or ship it as a branch, then `pi.worktree_remove` it. A clean owned checkout is released automatically on settle and close. |
| A sub-agent started from `origin/main` instead of my current code | The item's `create.base` or `worktree.base_ref` is `"fresh"` (the remote default branch). Use `base = "head"` (the default) to start from the commit your checkout is on; note that uncommitted changes never travel into a child checkout — commit first, or reuse an existing checkout by `path`/`name`. |
| A sub-agent's base cannot be resolved | A `create.base` git cannot resolve fails the item with `invalid base commit: <rev>` and nothing is spawned; pick a ref that exists (`git rev-parse <rev>`). On **revive**, an owned checkout whose recorded base is gone is retried at the repository `HEAD` before giving up. |
| Two children overwrite each other in one worktree | Items that name the same `worktree.path` (or the same `create.name`, which adopts the existing checkout) deliberately share one checkout; assignment isolates files, not privileges, and is **not a sandbox**. Give each child a distinct checkout or disjoint files (plus a read-only `tools` allowlist for scouts). |
| `:PiResume` is slow to list sessions / rows stay at `…` | The session metadata cache may be cold (first run or after deleting it) or invalidated by changed transcripts; rows fill in the background, and the cache is safe to delete. See [Slow :PiResume listings](#slow-piresume-listings). |
| `:PiResume` reports it cannot recover a worktree | The session's checkout is gone and there is neither an applied integration record nor a snapshot to rebuild it from, so the picker refuses rather than opening the transcript in the main checkout. See [Resuming across worktrees](worktrees.md#resuming-across-worktrees). |
| `Worktree '<name>' belongs to a different repository: <actual repo> (expected <root>)` | `worktree=<name>` / `pi.worktree_open({ name = … })` — and the resume recovery — resolved `<repo>/.worktrees/<name>` to a checkout of a **different** repository: two clones side by side, a shared parent directory, or a `.worktrees/` copied from elsewhere can each hold their own `<name>`. Nothing was created, opened or removed. Resolve the name in the repository that owns it (`repo_cwd`, or start the session there), or open the checkout by `cwd`, which needs no name resolution. `Cannot determine the repository of worktree '<name>' at <path>` is the same refusal when ownership cannot be established at all (not a linked worktree, or unreadable git metadata). See [Worktrees → Opening a session in a worktree](worktrees.md#opening-a-session-in-a-worktree). |
| `pi.worktree_remove()` refuses to remove a worktree | A π process is still running with that checkout as its cwd. Close it first (`:PiStop`, `:PiSubClose`, `x` in `:PiSessions`) — check `:PiSessions` for a session you forgot, and the notification names the session. The guard also catches a child that only *inherited* the checkout (a sub-session of a session that already ran in a worktree): it owns no worktree metadata, so it is matched by its process cwd. |
| Snapshot failed / worktree NOT removed | The snapshot runs before any deletion and aborts the removal when it cannot be **written** (the path is under the repository's git dir — check permissions and free space) or when the patch cannot be captured **completely**: more than 20 000 untracked files, or an untracked path a patch cannot represent (typically a directory holding its own git repository). The error names the offending path — commit, ignore or delete it and retry; `pi.worktree_apply` shares the same capture rules. With `worktree.snapshot_before_remove = false` removal skips the snapshot. |
| `pi.worktree_apply()` reports "Failed to read the worktree diff" | The worktree's patch cannot be captured completely (same rules as a snapshot: too many untracked files, or an untracked nested repository). Nothing is applied — commit, ignore or delete that path, then retry. See [Worktrees](worktrees.md#applying-a-patch). |
| `pi.worktree_apply()` asks "Apply into a live checkout?" | Expected, not an error: a π session is running **in the main checkout**, so the apply would rewrite files its agent may be using mid-turn. Cancelling writes nothing; confirming applies, after re-checking that the session you were warned about is still the only one there. Close that session (`:PiStop`) first if you want the write to go through without the extra prompt. See [Worktrees](worktrees.md#applying-a-patch). |
| `pi.worktree_apply()` says the main checkout "now has a running π session" | The re-check before the write found a *different* session than the one you confirmed (it started while the dialog was open, or in the gap up to the write). Nothing was applied — retry once that session is closed, or after the checkout is free. |
| Statusline component shows stale data | The statusline is pushed from RPC events; if they stopped flowing, `rpc.log` will show the gap. |
| Terminal tab / statusline shows no π status | OSC 7501 is on by default and silently ignored by terminals that do not support it — check `terminal_status.enabled`, `allow-passthrough on` for tmux ≤ 3.8, the WezTerm `user-var-changed` hook. See [Terminal status shows nothing](#terminal-status-shows-nothing). |
| Unhandled event warning | pi2.nvim doesn't yet know about a new event type the backend is sending. Please [open an issue](https://github.com/zgs225/pi2.nvim/issues) with the event name and a snippet of `rpc.log`. |
| Prompt paste shows `^[[106;5u` instead of a line break | The terminal pasted Ctrl+J as Kitty CSI-u (or `^[[27;5;106~` / `^[[13;2u`) instead of LF. π rewrites those sequences in the prompt paste handler. Type a newline with `<S-CR>` (or `<C-j>`); `<CR>` still submits. |
| `:PiTree` shows "Failed to decode RPC message: Found too many nested data structures" | The `get_tree` response for a very long session (roughly 500+ messages) is deeper than Neovim's built-in JSON decoder allows. See [Deep RPC payloads](#deep-rpc-payloads) below. |


## Goal

Common goal symptoms and fixes:

- **`/goal` and `:PiGoal` do nothing or report the extension unavailable** — check `:checkhealth pi` for the goal extension lines. `goal.enabled = false` disables injection into parent RPC processes; `extensions/goal.ts` must exist; pi must be **1.10.0+** (older versions fail to load the extension — no crash, upgrade pi or disable the feature). A running session that was spawned while disabled needs a fresh session after re-enabling.
- **Configuration change did not apply** — all goal options except the spawn-time injection check are re-read live from the runtime JSON file `PI_NVIM_GOAL_FILE`, so a later `setup()` applies to already-running sessions; invalid values fall back to their defaults.
- **Goal stays paused with `recovered`** — an active goal loaded after reopening/resuming the session, fork/clone or a `/tree` branch switch is paused deliberately. Run `/goal resume` (or `<Space>` in the Goal panel) to continue. `achieved` cannot be resumed; `blocked` can.
- **Goal paused with `budget_exhausted`** — `turns_used` reached `max_turns`. `/goal resume` refuses until you raise the budget: `/goal edit` (or the panel `e`) to set a larger `turns`, then resume. `turns = 0` means unlimited.
- **Goal paused with `no_progress` or `evaluator_error`** — `no_progress` hits `goal.no_progress_limit` consecutive `continue` verdicts with `progress = false` (`0` disables); `evaluator_error` hits two consecutive failed evaluations (each call retried once). Resume resets both counters. For evaluator errors check the configured `goal.evaluator.model` (`provider/modelId`) is available — an unavailable configured model warns and falls back to the session model. Evaluator usage is tracked separately as `goal-evaluator` in session stats and in `goal.evaluator_usage`.
- **Verify command fails or times out** — only an evaluator `done` triggers `verify`; it runs `sh -c <verify>` in the session cwd with `goal.verify_timeout_ms` (default 120000) and captures at most `goal.verify_max_output_bytes` (default 8192). Non-zero/timeout turns into a `continue` verdict with the output tail fed to the next goal turn; exit 0 is required for `achieved`. A configured verify command has the final say. A `blocked` verdict never runs verify.
- **Timed loops stopped firing** — while a session has an active goal, timed `/loop` turns are deferred; they resume once the goal pauses, finishes or is cleared. Pause or clear the goal to release them.
- **`/goal edit` says there is no goal to edit** — the Goal form edits an existing goal; start one with `/goal <objective> …`. Objective is multiline (newlines are shown flattened on its row but preserved when saved). The form is a read-only, normal-mode modal: a rejected submit keeps the float open, selects the offending field and shows an `Error: <message>` line, and changes nothing — fix the value and submit with `s` (or `<CR>` on **Save goal**), or press `q` / `<Esc>` to cancel.
- **`/goal` rejects a long pasted objective or complains about an unknown flag** — only the six documented flags (`--done`, `--verify`, `--turns`, `--tokens`, `--cost`, `--time`) are parsed; any other `--...` text (e.g. `--vad-only` in pasted markdown or code blocks) stays in the objective verbatim, and a standalone `--` ends flag parsing so everything after it is objective text. The objective cap is 20000 characters after trimming, so a long pasted markdown objective now starts instead of failing.
- **Goal tag or panel empty** — the tag `◎ Goal · turn <n>/<max>` (`◎ Goal · turn <n>` without a budget) is UI-only for goal-driven turns, and the panel receives state from backend `pi2_goal_state` / `pi2_goal_digest` entries plus a digest on startup/branch switch; it never scans session history. If custom entries are missing from an older session, the goal simply is not present. A branch switch (`:PiTree`), fork, clone or `--fork` worktree session clears a stale mirror even when `goal.enabled = false` and no digest arrives, while a digest for the new conversation is kept; malformed stored goal entries are ignored rather than clearing an existing goal. See [Goal](goal.md) and [Sessions → Goal state across branches](sessions.md#goal-state-across-branches).

## Deep RPC payloads

Neovim's `vim.json` (the bundled lua-cjson library) hard-caps JSON nesting at 1000 levels, which cannot be raised at runtime. The pi backend nests the session tree one level **per message**, so `get_tree` responses for long sessions — and with it `:PiTree` — used to fail with `Failed to decode RPC message: Found too many nested data structures (1001) at character N`, and the tree picker never opened.

Since 2026-08-11 pi2.nvim ships its own depth-tolerant JSON decoder (`pi.json`) as a fallback: incoming RPC lines that cjson refuses are re-decoded with it, so `:PiTree` works for sessions up to roughly 4000 messages (the fallback's defensive depth cap). Only when both decoders fail does the warning still appear — normally a sign of a genuinely malformed line; enable [RPC debug logging](#rpc-debug-logging) and check `rpc.log` in that case.
