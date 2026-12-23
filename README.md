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

**π²** (pi2.nvim) is a coding agent for Neovim, built on the [pi](https://pi.dev) engine. It drives `pi --mode rpc` and supplies what the engine leaves to the editor: the agent's own tab — it takes the tab over when you call it and hands your buffer back, cursor intact, when it hides — edits you approve in a two-way diff, sessions and sub-sessions per tab, and isolated git worktrees for parallel work. Code is something you look at on demand rather than something that holds half the screen: `gf` on a path in the conversation opens it in its own tab, and `:q` puts you back with the agent. The Lua namespace keeps the `pi` name for compatibility — you still `require("pi")` and use the `:Pi*` commands.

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

- **Agent-first by default** — `<leader>ap` takes over the current tab and gives it back, with your buffer and cursor, when the agent hides; on a tab with several windows the agent opens its own tab instead of squeezing into a split. Code is one `gf` away and opens in its own tab, so the agent column never shrinks. → [Interface](doc/ui.md)
- **Ask with real context** — `@mentions` (files, `#L12-20` ranges, `@git-diff`, `@lsp-errors`, `@quickfix`, your own providers), slash commands, image attachments, and `!` direct bash. → [Usage](doc/usage.md#mentions)
- **Review before it lands** — with the diff-review extension from [`contrib/permission/`](contrib/permission/README.md) installed, an `edit`/`write` is intercepted into a two-way diff you can edit, annotate with review notes, accept or reject — that interception is opt-in: π² ships no permission system, and without the extension edits land directly. `:PiDiff` needs no extension and reviews everything the session already changed. → [Diff review](doc/diff-review.md)
- **Plan and track** — the agent keeps a `todo_write` checklist mirrored into the `:PiTodo` panel, and `:PiCompactions` gives every compaction a row with jump/diff/re-run. → [Todo list](doc/usage.md#todo-list)
- **Pursue a goal autonomously** — `/goal <objective> [--done <text>] [--turns N] [--tokens N] [--cost X] [--time 2h] [--verify <cmd>]` sets a session goal and starts working toward it; an independent evaluator (no tools) judges each goal-driven turn's evidence, an optional verify command is the final gate, and guardrails pause on no progress, evaluator failures, budget exhaustion (turns, tokens, cost or active time), abort/error or a branch switch. A model-maintained `.pi/goal.md` plan is fed to the next turn and the evaluator. Persisted per session on the active branch, with a Goal panel (`:PiGoal`), a seven-field edit form (`/goal edit`), a statusline `goal` component and a small Lua API. → [Goal](doc/goal.md)
- **Loop on a schedule** — `/loop 10m [prompt]`, `/loop pace=auto 10m [prompt]`, `/loop cron="0 9 * * 1-5" tz=Asia/Shanghai [prompt]` or `/loop at=09:30 [prompt]` (or `:PiLoop start …`) repeats a prompt in the current session — bare `/loop` or `:PiLoop form` opens an interactive Loop Builder form (also `n` in the Loops panel), while an options-only start uses the project/user `.pi/loop.md` prompt (resolved on every round), falling back to a built-in default — with interval schedules (and `pace=auto` for a model-chosen dynamic delay via an HTML marker in the final assistant text, clamped to `loop.self_paced.min_interval_ms`/`max_interval_ms`, hidden from rendering and copy) or strict five-field cron/`at=HH:MM` schedules in an optional IANA time zone (`tz=`, default `loop.cron.default_tz` or local, DST-aware, optional `loop.cron.jitter_ms`), an optional `context=fresh` mode that runs each round in a clean dedicated `loop_round` child session (default `context=reuse` keeps the session conversation; `loop.keep_rounds` retains recent round rows while JSONL files stay on disk), plus Claude-style safety limits (1-minute interval floor, 10-minute default, 30-day expiry, at most 50 loops, one loop-triggered turn at a time, pause on abort or 3 consecutive errors), an optional `until=…` completion condition that stops the loop when a round's assistant text contains the marker, a statusline `loop` component and a Loops panel (`:PiLoop`) for pause/resume/run/stop and preview. Loops are session-scoped and persisted per session by default (restored on resume/restart, discarded when the conversation is replaced; `loop.persist = false` disables persistence), and add no LLM tools. → [Loops](doc/usage.md#loops)
- **Parallelise** — a parent session spawns sub-sessions with their own model and thinking level, watches them live in a read-only viewer, and steers them with `dispatch_subagents` / `wait_subagents`. → [Sessions](doc/sessions.md#sub-sessions)
- **Isolate** — `:PiNewTab worktree=<name>` gives a conversation its own git checkout, with `pi.worktree_apply` / `worktree_ship` / `worktree_remove` for the git side. → [Worktrees](doc/worktrees.md)
- **Stay in flow** — blocking requests land in an attention queue instead of stealing focus, a finished turn notifies you, queued steer and follow-up messages are labelled, and buffers the agent edits reload in place. The same attention and run state reaches your terminal tab — idle, working, done, blocked or failed — through OSC 7501, so you can watch it from outside Neovim. → [Attention](doc/attention.md), [Terminal status](doc/attention.md#terminal-status-osc-7501)
- **Let the model ask you** — the `ask` tool poses up to four multiple-choice questions in a vim-keyed float, so a decision only you can make comes back as an answer. → [The ask tool](doc/ask.md)
- **Extend the engine** — TypeScript extensions, thirteen of them bundled (goal, sub-agents, todo, background tasks, ask, compaction, titles, vision, model scope, tree, search tools, parallel-tool guidance, progress-update guidance). → [Extensions](doc/extensions.md)

## Screenshots

<table>
  <tr>
    <td align="center"><img src="assets/chat.png" alt="three-column chat"><br><sub>Chat in the side layout: conversation, sessions on the left, todo and tasks on the right.</sub></td>
    <td align="center"><img src="assets/tools.png" alt="tool and thinking blocks"><br><sub>Tool blocks, a thinking block and an inline tool in one turn.</sub></td>
    <td align="center"><img src="assets/diff-review.png" alt="diff review"><br><sub>A proposed edit in the two-way diff review, with a review note.</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="assets/subsessions.png" alt="sub-sessions viewer"><br><sub>The read-only sub-session viewer streaming a child, next to the background tasks panel.</sub></td>
    <td align="center"><img src="assets/sessions.png" alt="sessions overview"><br><sub><code>:PiSessions</code>: every live session and its children in one tree.</sub></td>
    <td align="center"><img src="assets/model-picker.png" alt="model picker"><br><sub><code>:PiSelectModel</code> over the models your setup curates.</sub></td>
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
- **`pi` CLI in `$PATH`** — **0.65.2+** overall. Per-feature floors: the [vision fallback](doc/usage.md#vision-fallback) needs **0.81.0+**, [auto session titles](doc/sessions.md#auto-session-titles) **0.44.0+**, the [background tasks](doc/usage.md#background-tasks) extension **0.85.1+**, [progress-update reminders](doc/extensions.md#bundled-progress-update-extension-extensionsprogress-updatests) **0.87.0+**, deleting a queued message **1.1.0+**, the [goal](doc/extensions.md#bundled-goal-extension-extensionsgoalts) extension **1.10.0+**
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

Powered by the [pi](https://pi.dev) engine. The visual foundation began as [`alex35mil/pi.nvim`](https://github.com/alex35mil/pi.nvim); π² has since grown into an independent agent. MIT licensed, upstream copyright retained.
