```text
            ████████████████████████    █████
              ██                ██          ██
              ██                ██       ████
              ██                ██      ██
              ██                ██      █████
              ██                ██
              p i ²    ·    p i 2 . n v i m
```

# π² — a coding agent for Neovim

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Neovim](https://img.shields.io/badge/Neovim-0.10%2B-green.svg?logo=neovim)](https://neovim.io)
[![pi](https://img.shields.io/badge/pi-0.65.2%2B-blue.svg)](https://pi.dev)

**π²** (pi2.nvim) is a coding agent for Neovim, built on the [pi](https://pi.dev) engine. Hand it a goal and it pursues it autonomously across turns — an independent evaluator judges each turn's evidence, a verify command has the final say, and guardrails pause instead of burning budget — or put recurring work on a schedule with loops. Run sub-sessions in parallel in isolated git worktrees, steer them mid-run, and review an edit in a two-way diff before it lands. It takes the tab over when you call it and hands your buffer back, cursor intact, when it hides; `gf` opens a path from the conversation in its own tab and `:q` returns you to the agent. The Lua namespace keeps the `pi` name for compatibility — you still `require("pi")` and use the `:Pi*` commands.

<!-- GitHub's Markdown sanitizer drops <video> and never embeds a repository-hosted
     .mp4, so the hero is an animated GIF committed to the repo and the mp4 is the
     click-through for the full-quality version. Regenerate both with
     `bash scripts/demo/capture.sh` (runs on a private Xvfb display — it never takes
     your focus). -->
<p align="center">
  <a href="assets/demo.mp4"><img src="assets/demo.gif" alt="π² in Neovim: ask, watch the tools run, review the diff, accept it" width="1100"></a>
</p>

<p align="center"><sub>Ask, watch the tools run, review the diff, accept it — <a href="assets/demo.mp4">full-quality MP4</a></sub></p>

## Install

### 1 · Requirements

- Neovim 0.10+
- the `pi` CLI on your `$PATH` — **0.65.2+** (`pi --version`)
- [`MeanderingProgrammer/render-markdown.nvim`](https://github.com/MeanderingProgrammer/render-markdown.nvim) — the default chat-history renderer

The [Requirements](#requirements) section lists the optional pieces and the per-feature `pi` version floors.

### 2 · Add it to your plugin manager

lazy.nvim:

```lua
{
    "zgs225/pi2.nvim",
    dependencies = {
        -- default chat-history renderer (render.engine = "render-markdown")
        "MeanderingProgrammer/render-markdown.nvim",
        -- optional, only for :PiPasteImage (clipboard image paste)
        "HakonHarnes/img-clip.nvim",
    },
    config = true, -- require("pi").setup()
}
```

vim.pack:

```lua
vim.pack.add({
    "https://github.com/zgs225/pi2.nvim",
    "https://github.com/MeanderingProgrammer/render-markdown.nvim",
})

require("pi").setup()
```

`setup()` with no arguments is the intended first install: the three-column side layout, the session list, the todo panel and the global keymaps below are the defaults. Every option is documented in [Configuration](doc/configuration.md).

### 3 · Verify

Run `:checkhealth pi`. It reports the `pi` executable and its version, your Neovim version, and whether the default renderer's dependencies resolve. Fix what it flags — for a `pi` outside `$PATH`, set `cli = { bin = "/absolute/path/to/pi" }`.

<details>
<summary>Installing with an agent</summary>

Hand this to your coding agent:

> Install the `pi2.nvim` Neovim plugin for me.
>
> 1. Detect the plugin manager from my config (usually `init.lua` under `stdpath("config")`) — lazy.nvim, `vim.pack`, packer, … — and follow its spec conventions. Ask me if you cannot tell.
> 2. Add `zgs225/pi2.nvim` plus its required dependency `MeanderingProgrammer/render-markdown.nvim`, which the default history renderer (`render.engine = "render-markdown"`) needs. `HakonHarnes/img-clip.nvim` is optional (only `:PiPasteImage` uses it). Use the specs under [Install](#install) as reference.
> 3. Ensure `require("pi").setup()` runs after the plugin loads, with defaults. Do not add options or keymaps I have not asked for — the global `<leader>ap` entry points are registered by `setup()` already.
> 4. Verify with `:checkhealth pi` and fix anything it reports (missing `pi`, an old `pi` version, an unresolvable renderer dependency).

</details>

## First 60 seconds

1. Open a project and press `<leader>ap` — the agent takes the tab over, in the side layout with the session list, the todo checklist and the background tasks panel docked around the chat. `<leader>ap` again hands the tab back to the buffer you were in.
2. Type what you want; `@path/to/file#L12-20` pins the exact region you mean.
3. `<CR>` submits — `<Esc><Esc>` aborts a running turn, `<Tab>` in the prompt cycles the current model's thinking level (insert or normal mode) while `<Tab>` in the history expands the block under the cursor, `gf` on a path opens that file in its own tab (`:q` returns to the agent).
4. `:PiDiff` shows everything the session already changed — a file list plus the selected file's diff; `<CR>` jumps to the changed line. For a two-way review *before* the write, install the diff-review extension from [`contrib/permission/`](contrib/permission/README.md), then `<leader>da` accepts (your tweaks in the right pane are what gets written) and `<leader>dr` rejects.
5. `<leader>am` switches model, `<leader>as` shows every live session, `:PiResume` reopens an old one for this checkout.

## What you get

- **Pursue a goal autonomously** — `/goal <objective> [--done <text>] [--verify <cmd>]` keeps scheduling turns until an independent evaluator and your verify command agree it is done; guardrails pause instead of burning budget, a model-maintained plan file in the session directory steers the next turn, and the Goal panel (`:PiGoal`) keeps it supervised. → [Goal](doc/goal.md)
- **Loop on a schedule** — `/loop 10m [prompt]`, five-field `cron` with `tz`, `at=HH:MM`, or self-paced `pace=auto` intervals, with `context=fresh` clean rounds and `until=TEXT` stops; bare `/loop` or `:PiLoop form` opens the interactive Loop Builder, and loops persist per session in the Loops panel (`:PiLoop`) and statusline `loop` component. The fresh loop UI is unified around a read-only task projection and a per-session ledger: **task cards** update in place in the chat history (`<CR>` expands the round list; `gL` opens the **Loop Console** task center at that task), `:PiLoop console` is the task center, `:PiSessions` shows grouped loop rows with live progress, and rounds open in the read-only viewer (never revived or promoted); `loop.keep_rounds` trims only session-tree manifest rows, not the ledger or read-only rounds, history caps (200 rounds/loop, 500 events, last 4 MiB) report truncation and older rounds are not backfilled, and a fresh loop parent gets a deterministic `Loop: …` title fallback even with AI titles off. → [Loops](doc/usage.md#loops), [Loop Builder](doc/usage.md#loop-builder-form)
- **Parallelise and steer sub-sessions** — a parent spawns sub-sessions with their own model and thinking level, watches them stream read-only, waits on batches, and sends mid-run steering with `message_subagent`; per-child tool allowlists and optional worktrees keep parallel workers out of each other's files. → [Sessions](doc/sessions.md#sub-sessions), [Worktrees](doc/worktrees.md#sub-sessions)
- **Review before it lands** — with the diff-review extension from [`contrib/permission/`](contrib/permission/README.md) installed, an `edit`/`write` is intercepted into a two-way diff you can edit, annotate with review notes, accept or reject; that interception is opt-in: π² ships no permission system, and without the extension edits land directly. `:PiDiff` needs no extension and reviews everything the session already changed. → [Diff review](doc/diff-review.md)
- **Stay in flow** — blocking requests queue into an attention queue instead of stealing focus, a finished turn notifies you, the `ask` tool poses up to four multiple-choice questions in a vim-keyed float, and long commands can run as background bash tasks in `:PiTasks`. The same run state reaches your terminal tab — idle, working, done, blocked or failed — through OSC 7501. → [Attention](doc/attention.md), [Terminal status](doc/attention.md#terminal-status-osc-7501), [The ask tool](doc/ask.md), [Background tasks](doc/usage.md#background-tasks)
- **Isolate** — `:PiNewTab worktree=<name>` gives a conversation its own git checkout at `<repo>/.worktrees/<name>`, with `pi.worktree_apply` / `worktree_ship` / `worktree_remove` for the git side; sub-session spawn items can borrow or create their own checkout. → [Worktrees](doc/worktrees.md)
- **Editor-native, with grouped rendering** — `<leader>ap` takes the tab over and hands your buffer and cursor back; the default grouped layout folds a run of thinking and tool calls into one summary row with a live activity row while it executes and pinned failure rows plus a per-file edit ledger while collapsed (`<Tab>` expands, `gf` opens a path in its own tab, `:q` returns). Mentions (`@path#L12-20`, `@git-diff`, `@lsp-errors`, `@quickfix`), slash completion, the `:PiTodo` checklist, `:PiCompactions` and faithful transcript replay are built in. → [Grouped rendering](doc/usage.md#grouped-assistant-rendering), [Usage](doc/usage.md), [Interface](doc/ui.md)
- **Extend the engine** — TypeScript extensions are first-class, with thirteen bundled: goal, sub-agents, todo, background bash tasks, ask, compaction, titles, vision, model scope, tree, search tools, parallel-tool guidance and progress-update guidance. → [Extensions](doc/extensions.md)

## Screenshots

<table>
  <tr>
    <td align="center"><img src="assets/chat.png" alt="grouped chat, side layout"><br><sub>Grouped chat in the side layout: a turn folded into one run with its edit ledger, beside Todo and Tasks.</sub></td>
    <td align="center"><img src="assets/tools.png" alt="expanded run with tool blocks"><br><sub>The same turn with its run expanded: thinking block, inline read and the edit diff.</sub></td>
    <td align="center"><img src="assets/diff-review.png" alt="diff review"><br><sub>A proposed edit in the two-way diff review, with the keymap dialog open.</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="assets/subsessions.png" alt="sub-session viewer"><br><sub>The read-only sub-session viewer showing the child's module explanation while the background task runs.</sub></td>
    <td align="center"><img src="assets/sessions.png" alt="sessions overview"><br><sub><code>:PiSessions</code>: the parent session, its child and a second session in one tree.</sub></td>
    <td align="center"><img src="assets/model-picker.png" alt="model picker"><br><sub><code>:PiSelectModel</code> over the models your setup curates.</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="assets/goal.png" alt="goal panel"><br><sub>The Goal panel on an achieved goal: budget, usage, latest verdict and history beside the chat.</sub></td>
    <td align="center"><img src="assets/loop-builder.png" alt="loop builder form"><br><sub>The Loop Builder form filled with a 15m interval, 5 max rounds and a custom prompt.</sub></td>
    <td align="center"><img src="assets/ask.png" alt="ask float"><br><sub>The <code>ask</code> float on question 2 of 3, with the completed first question shown as a chip.</sub></td>
  </tr>
</table>

<details>
<summary>More demos</summary>

https://github.com/user-attachments/assets/2ab6ea5c-7c52-4977-8a12-b5dee55affaa

https://github.com/user-attachments/assets/c94b0099-f2d3-403a-962b-69bc23b78fb1

https://github.com/user-attachments/assets/eec9d926-724c-426d-a6ac-03c8a11530dc

https://github.com/user-attachments/assets/c20dfa72-79e4-4160-b7f0-6817b0793fda

https://github.com/user-attachments/assets/7b83bff0-b747-4232-9921-10a0955d58f7

https://github.com/user-attachments/assets/5f1b22a2-c682-4be1-8713-4155eca54437

https://github.com/user-attachments/assets/6df13dd4-2c1e-41c1-8be0-9ac71432e31d

https://github.com/user-attachments/assets/b1074303-1f16-40d8-8413-55a7cb88a687

https://github.com/user-attachments/assets/c4a7b6e6-cf13-454e-b073-f3205ac3eda6

https://github.com/user-attachments/assets/c8535554-ea69-4ea9-8098-6b63185bd410

https://github.com/user-attachments/assets/d2d595db-e11d-40b7-87b0-5124867e160e

https://github.com/user-attachments/assets/4d087f23-c459-496d-92b9-7540be7340ce

https://github.com/user-attachments/assets/f210246a-2427-4fdb-b679-eeb6ceae4538

</details>

## Keymaps

`setup()` registers the global entry points; everything else is buffer-local or yours to bind.

| Key | Action |
| --- | --- |
| `<leader>ap` | open / toggle the agent in the side layout |
| `<leader>aP` | start a session in a new tab |
| `<leader>as` | sessions overview (`:PiSessions`) |
| `<leader>ar` / `<leader>at` | resume a session / conversation tree (`:PiResume`, `:PiTree`) |
| `<leader>am` / `<leader>aM` | model picker / every available model |
| `<CR>` | submit the prompt |
| `<Esc><Esc>` | abort the running turn |
| `<Tab>` | prompt: cycle the current model's thinking level (insert / normal); history: expand / collapse the block under the cursor |
| `<leader>da` / `<leader>dr` | accept / reject the diff under review |
| `gy` | copy the message or tool block's source text |

Set `keymaps = { global = false }` to register none of the global entry points, and see [Keymaps](doc/keymaps.md) for the key-spec format, the stable `pi-chat-*` filetypes, and a complete per-buffer setup.

## Models & providers

Models are configured in `setup()` first: `models.cycle` curates the picker, `models.default` and `models.thinking` decide what a new session starts with, and both reach the engine over RPC at session start.

Switch mid-session with `<leader>am` (`:PiSelectModel`), `<leader>aM` (`:PiSelectModelAll`), `:PiCycleModel`, `:PiCycleThinking` (`<Tab>` in the prompt), `:PiSelectThinking`.

Provider credentials, the model catalogue and `enabledModels` live on the engine side (`~/.pi/agent/settings.json`) and are the second place to look — [Models](doc/models.md) covers both layers and the version floors.

## Requirements

- **Neovim 0.10+**
- **`pi` CLI in `$PATH`** — **0.65.2+** overall, last validated against **1.1.0**. Per-feature floors: [auto session titles](doc/sessions.md#auto-session-titles) **0.44.0+**, the [vision fallback](doc/usage.md#vision-fallback) **0.81.0+**, [model-scope mirroring](doc/models.md#version-compatibility) **0.83.0+**, the [background tasks](doc/usage.md#background-tasks) extension **0.85.1+**, [progress-update reminders](doc/extensions.md#bundled-progress-update-extension-extensionsprogress-updatests) **0.87.0+**, the compaction extension and the [ask tool](doc/ask.md) **1.6.0+**, deleting a queued message **1.1.0+**, the [goal](doc/extensions.md#bundled-goal-extension-extensionsgoalts) extension **1.10.0+**; `cli.args` flags are version-gated separately (`--no-mcp` / `--tools` wildcards **1.0.4+**, `--tools` `+name`/`-name` **1.1.0+**).
- **[`render-markdown.nvim`](https://github.com/MeanderingProgrammer/render-markdown.nvim)** — required by the default renderer (`render.engine = "render-markdown"`); `render.engine = "builtin"` is the treesitter fallback
- Optional: `nvim-treesitter`'s `markdown` parser for nicer history highlighting, [`img-clip.nvim`](https://github.com/HakonHarnes/img-clip.nvim) for `:PiPasteImage`, `blink.cmp` for completion in the prompt buffer

Run `:checkhealth pi` to verify all of it.

## Documentation

### Commands

Every `:Pi*` command is documented next to the feature it drives, and [API](doc/api.md) lists all of them with their Lua counterparts. The entry points you reach for first: `:Pi`, `:PiNewTab`, `:PiContinue`, `:PiResume`, `:PiSessions`, `:PiDiff`, `:PiTodo`, `:PiTasks`, `:PiLoop`, `:PiGoal`, `:PiSelectModel`.

### Guides

| Doc | What's inside |
| --- | --- |
| [Getting started](doc/getting-started.md) | Prerequisites, install, minimal `setup()`, first run, first-run failures |
| [UI](doc/ui.md) | Side and float layouts, the three columns, every panel, the statusline, tool blocks |
| [Keymaps](doc/keymaps.md) | Global entry points, per-buffer keys, key specs, stable filetypes |
| [Configuration](doc/configuration.md) | The full annotated `setup()` reference and project trust |
| [Models](doc/models.md) | Model and thinking-level config, pickers, provider auth, version compatibility |
| [Usage](doc/usage.md) | Prompt, mentions, slash commands, attachments, tool blocks, todo list, compaction, statusline |
| [Goal](doc/goal.md) | Session goals: `/goal`, independent evaluator, verify gate, guardrails, panel/form, persistence and API |
| [Sessions](doc/sessions.md) | One session per tab, continue/resume, sub-sessions, tree navigation, rewinding and cloning a conversation, compaction |
| [Diff review](doc/diff-review.md) | The two-way review, review notes, `:PiDiff`, the permission-extension protocol |
| [Attention](doc/attention.md) | The attention queue, dialogs, notifications, queue inspection |
| [The ask tool](doc/ask.md) | The questionnaire float, its keys, multi-select and free text, timeouts |
| [Extensions](doc/extensions.md) | Extension UI routing, custom blocks, and the bundled extensions |
| [Worktrees](doc/worktrees.md) | Isolated checkouts: create, open, apply, ship, remove, locks and retention |
| [API](doc/api.md) | The Lua API behind every command |
| [Highlight groups](doc/highlight-groups.md) | Every `Pi*` highlight group |
| [Troubleshooting](doc/troubleshooting.md) | `:checkhealth pi`, RPC debug logging, process lifecycle, triage |

## Contributing / License

Bug reports and pull requests are welcome. Before pushing, `make test`, `make smoke`, `make lint`, `make check` and `make docs-links` must pass; the toolchain is pinned in `.mise.toml`, and `.agents/skills/develop/SKILL.md` describes the workflow and the test stack.

[MIT](LICENSE)

## Credits

Powered by the [pi](https://pi.dev) engine. The visual foundation began as [`alex35mil/pi.nvim`](https://github.com/alex35mil/pi.nvim) by Alex Fedoseev; π² has since grown into an independent agent. MIT licensed, upstream copyright (Alex Fedoseev) retained alongside the project's own.
