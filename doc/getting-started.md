# Getting started

π² (`pi2.nvim`) is a coding agent for Neovim: you ask for a change, the agent reads and edits your
project, and every tool run and every proposed diff is shown in the editor for you to accept or
reject. The model call, the tool execution, provider credentials and the session file format come
from the **pi** engine (`pi --mode rpc`); π² is the frontend — the chat, tool blocks, diff review,
sessions, sub-sessions and side panels.

## Requirements

| Requirement | Version | Notes |
| --- | --- | --- |
| Neovim | **0.10+** | Required; `:checkhealth pi` reports older versions as an error |
| `pi` CLI | **0.65.2+** on `$PATH` | Run `pi --version`. Several features need a newer engine — see [Models & providers](models.md#version-compatibility) |
| A provider | — | At least one authenticated provider, configured on the engine side (see [Models & providers](models.md#the-engine-side)) |
| [render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim) | — | Powers the default chat-history renderer (`render.engine = "render-markdown"`) |

Optional, each only enabling one convenience:

- `nvim-treesitter` with the `markdown` / `markdown_inline` parsers — nicer history highlighting
  (both ship with Neovim ≥ 0.10, so this usually means "make sure they are installed").
- [`img-clip.nvim`](https://github.com/HakonHarnes/img-clip.nvim) — `:PiPasteImage`, and pasting a
  clipboard image straight into the prompt.
- `blink.cmp` — popup completion in the π prompt; the built-in completion works without it.

## Install

### lazy.nvim

```lua
{
    "zgs225/pi2.nvim",

    -- render-markdown.nvim powers the default history renderer; img-clip.nvim is
    -- optional and only needed for clipboard image paste.
    dependencies = {
        "MeanderingProgrammer/render-markdown.nvim",
        "HakonHarnes/img-clip.nvim",
    },

    -- Load on the first press of the default entry point instead of at startup.
    -- The lhs/rhs mirror the shipped `keymaps.toggle`; once loaded, π² installs
    -- that mapping itself and this stub is replaced.
    keys = {
        { "<leader>ap", function() require("pi").toggle({ layout = "side" }) end, desc = "π²: toggle" },
    },

    -- No options: the shipped defaults are a usable three-column layout.
    opts = {},
}
```

`keys` is what keeps the startup cost at zero: nothing of π² is loaded until you press
`<leader>ap`, and that press loads it *and* opens the chat (the prompt is usable in ~80–170 ms).

The one thing it costs is the backend's own boot: `pi --mode rpc` takes 1.3–2.8 s to answer its
first request, and with `keys` that boot lands on the first press. `startup.prewarm` can only
spawn ahead of the key if the plugin is already loaded, so if you want the **first** open warm,
replace `keys` with `event = "VeryLazy"`: π² then loads at startup (~20 ms, nothing visible) and
the first `<leader>ap` adopts the process that booted in the background (measured keypress →
backend ready 4.0 s → 60–80 ms). Either way the editor never freezes — the status-rebuild stall
that used to cost 0.6–1.8 s on a large session tree is gone.

### vim.pack (Neovim 0.11+)

```lua
vim.pack.add({
    "https://github.com/zgs225/pi2.nvim",
    -- Default history renderer (render.engine = "render-markdown"):
    "https://github.com/MeanderingProgrammer/render-markdown.nvim",
})

require("pi").setup()
```

`vim.pack` has no `keys`-style hook, so `setup()` runs at startup and the plugin loads then.

## Configure

The empty call is the recommended start — everything has a default:

```lua
require("pi").setup({})
```

`setup()` only registers commands, keymaps and autocmds; nothing connects to the engine until you
open the chat. How you hand it the options depends on your manager: `opts = {}` in a lazy.nvim spec
(or `opts = function() return {} end` when the options are computed), or a plain
`require("pi").setup({})` after `vim.pack.add`.

When you do want to change something, these are the three knobs worth changing first:

```lua
require("pi").setup({
    models = { default = "anthropic/claude-sonnet-4-6", thinking = "high" },
    layout = { default = "side", side = { width = 0.55 } },
    keymaps = { toggle = "<leader>aa" },
})
```

`models.default` and `models.thinking` are applied to the sessions π² starts; a resumed session
keeps the model stored in its own session file. `layout.side.width` is a fraction of the editor
width (`< 1`) or a column count (`>= 1`). The full option list is in
[Configuration](configuration.md); the interface roughly those options shape is in
[Interface](ui.md).

## Verify

```vim
:checkhealth pi
```

A healthy install reports OK for all of these (the exact lines come from `lua/pi/health.lua`):

- `Neovim >= 0.10`.
- A found `pi` executable, and its version inside the supported range
  (`pi version <v> is within supported/validated range (min=0.65.2, validated=1.1.0)`). A version
  **newer** than `1.1.0` is a warning, not a failure.
- The `treesitter markdown parser found` / `markdown_inline parser found` lines (info-level:
  highlighting is limited without them).
- `render-markdown.nvim found` — a **warning** names this line when the default renderer is
  configured and the plugin is missing.
- `layout.side.full_tab` holds a supported value, and the chat column is wide enough at your current
  editor width (`Chat column <n> columns wide at <m> editor columns`).
- The bundled extensions π² injects (`tree`, auto-title, model-scope bridge, background bash tasks,
  compaction, ask, goal) are present, and the pi version satisfies each one's floor.

Optional-plugin lines (`img-clip.nvim`, `blink.cmp`) are informational. An abridged healthy report:

```text
pi.nvim
- OK Neovim >= 0.10
- OK `pi` executable found
- WARNING pi version `1.7.0` is newer than last validated `1.1.0` (expected to work, but not validated yet)
- OK treesitter `markdown` parser found
- OK render-markdown.nvim found
- OK `layout.side.full_tab` = `always`
- OK Chat column 96 columns wide at 200 editor columns
```

## First 60 seconds

1. Open a project (`cd` into the repository, open a file).
2. Press `<leader>ap` — the chat opens in the side layout with the sessions list on the left and the
   plan/tasks panels on the right, and the cursor lands in the prompt.
3. Type a request, `@mention` a file to point at it (`@path/to/file`, `@path/to/file#L12-20`), and
   press `<CR>`.
4. Watch the turn: thinking blocks, then tool blocks per call; the statusline spinner and elapsed
   time live in the prompt's center. Press `<Tab>` on any block to expand it.
5. When the agent proposes an edit, a two-way diff opens for it — accept or reject with the keys
   its winbar shows (`<Leader>da` / `<Leader>dr` by default); nothing is written before you accept.
6. Press `<leader>am` to switch model at any time; the `model` statusline component updates
   immediately and the session keeps that model, including across `/new`.
7. Press `<leader>as` for the session list — every live session, one per tab, with a status dot.
   `<CR>` on a row jumps to that tab.

> Step 5 needs the diff-review permission extension — π² ships no permission system and does not
> intercept edits on its own. Without it, edits land directly and `:PiDiff` reviews them afterwards.
> Install it from a checkout of this repository with
> `mkdir -p ~/.pi/agent/extensions/permission && cp contrib/permission/index.ts ~/.pi/agent/extensions/permission/index.ts`
> and restart the session ([Diff review](diff-review.md#you-need-a-permission-extension)).

Keybindings beyond these: `<leader>aP` opens a session in a new tab, `<leader>as` the session list,
`<leader>ar` resumes a previous session, `<leader>at` shows the conversation tree, `<leader>aM` picks
from *all* models. The background-task panel (`:PiTasks`) ships without a mapping — bind it with
`keymaps.tasks`. The complete table, and how to bind your own, is [Keymaps](keymaps.md).

## First-run problems

| Symptom | Cause | Fix |
| --- | --- | --- |
| `E492: Not an editor command: Pi` / nothing opens | π² never loaded, or `pi` is not on `$PATH`. `:checkhealth pi` says `` `pi` executable not found in PATH `` | Install the `pi` CLI from <https://pi.dev>; if it lives outside `$PATH`, point at it: `require("pi").setup({ cli = { bin = "/absolute/path/to/pi" } })` |
| The chat opens but the turn fails with `No models available` | The engine has no provider configured (or its credentials are not visible to the process Neovim spawned) | Configure a provider on the engine side — see [Models & providers](models.md#failure-modes) |
| History renders with no headings, bullets or code-block chrome, and one warning about `render-markdown` | The default renderer's dependency is missing | `:Lazy install MeanderingProgrammer/render-markdown.nvim` (or your manager's equivalent), or opt into the built-in renderer: `require("pi").setup({ render = { engine = "builtin" } })` |
| `:checkhealth pi` warns `Chat column is only <n> columns wide at <m> editor columns`, panels look squeezed | A narrow editor with three columns: two panel columns at their default share leave the chat under the 40-column floor | `:PiToggleLayout` to float (the float is 120 columns wide regardless of the editor), or shrink the panel shares: `require("pi").setup({ sessions_list = { width = 0.15 }, todo = { panel = { width = 0.15 } } })` |

More — RPC logging, the first-open cost, a run that never answers, worktree and sub-session
failures — is in [Troubleshooting](troubleshooting.md).