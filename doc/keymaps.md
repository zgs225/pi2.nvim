# Keymaps

π² ships seven global entry points by default and a small set of buffer-local keys. Everything else is left to you: keymaps are personal, and most people already have a leader layout they like. The [public API](api.md) covers whatever the defaults do not; what those keys open onto — layouts, panels, the statusline — is described in [UI](ui.md).

## Global entry points (default)

`setup()` registers these seven mappings in normal mode unless you turn them off:

| Key | What it does | Command | Config key |
| --- | --- | --- | --- |
| `<leader>ap` | Open the agent in the side layout and focus the prompt; press again to hide it | `:Pi layout=side` | `keymaps.toggle` |
| `<leader>aP` | Start a session in a new tab | `:PiNewTab` | `keymaps.new_tab` |
| `<leader>am` | Pick a model from your configured list | `:PiSelectModel` | `keymaps.model` |
| `<leader>aM` | Pick from every model the backend offers | `:PiSelectModelAll` | `keymaps.model_all` |
| `<leader>as` | Open the session list | `:PiSessions` | `keymaps.sessions` |
| `<leader>ar` | Resume a previous session of this project | `:PiResume` | `keymaps.resume` |
| `<leader>at` | View the current session's conversation tree | `:PiTree` | `keymaps.tree` |

The background-task panel is shipped **without** a mapping: it is a power tool, not a way in to π², and the agent opens it when you ask for background work. Bind it if you want it — `keymaps.tasks = "<leader>aT"`, or the `:PiTasks` command.

Every mapping carries a `π: ` description prefix, so `:map` and which-key surface it. Rebind one by giving its config key a different lhs, and drop one with `false`:

```lua
require("pi").setup({
    keymaps = {
        toggle = "<C-,>", -- your own entry point
        sessions = false, -- no mapping for the session list
        tasks = "<leader>aT", -- opt-in: the task panel ships unmapped
    },
})
```

`keymaps.global = false` skips all seven and leaves registration entirely to you — the [Recommended extras](#recommended-extras) below are a starting point for that. The keys are documented in [Configuration](configuration.md).

## Inside π windows

What π² does bind on its own:

- Submission keys in the prompt buffer (`<CR>`, `<A-CR>`, `<S-CR>` — see [Usage → Prompt](usage.md#prompt)).
- `<Esc>` / double-`<Esc>` abort gestures (see [Usage → Aborting](usage.md#aborting-with-double-esc)). The gesture covers a running compaction too, and a cancelled compaction is reported as a cancellation, not a failure.
- `<C-p>` / `<C-n>` / `<Up>` / `<Down>` prompt-history recall (see [Usage → Prompt history](usage.md#prompt-history)).
- `gL` in the **history buffer** opens the [Loop Console](#loop-console-piloop-console) on the loop whose card is under the cursor, or without a loop target off a card. `<CR>` in the history buffer toggles the loop task card under the cursor (expands it to list the ledger rounds, or collapses it); `<CR>` off a card is a no-op. Both are buffer-local to the history panel (`pi-chat-history`).
- `<Tab>` in the **prompt buffer** (`pi-chat-prompt`) cycles the current model's thinking level, in both insert and normal mode. It is configured by `prompt.keys.cycle_thinking` (default `"<Tab>"`, accepts [key specs](#key-specs), and `false` disables it) — so by default inserting a literal `\t` in the prompt is intentionally no longer possible through `<Tab>`. When a completion popup (e.g. blink.cmp) is open, the completion engine can still use `<Tab>` to select candidates — π installs its mapping before `InsertEnter` and blink wraps it as a fallback; with the menu closed, `<Tab>` cycles the thinking level. In the history buffer `<Tab>` still expands/collapses the block under the cursor — the startup block, a compaction summary, a [grouped run](usage.md#grouped-assistant-rendering) of thinking/tool calls, a thinking block or a tool block — and outside π windows the key is unchanged. `gf` open-file-under-cursor (the file opens in its own tab, `:q` returns to the agent), `dd` delete-queued-message and `gy` copy-message in the history buffer.
- `gy` on a message copies its **source** text (see [Usage → Copying messages](usage.md#copying-messages)); `[count]gy` copies that many consecutive messages, and in visual mode `gy` copies the selected range. `yy` is **not** remapped: it stays vim's yank (the line on screen, `[count]` lines), and [`:` `'<,'>PiCopy`](usage.md#copying-messages) does the source-text copy for a range from the command line. The key is configurable through `copy.key` (`gy` by default, see [Configuration](configuration.md)).
- `[[` / `]]` turn navigation in the history buffer and in the prompt buffer (normal mode): previous / next turn, count-aware (`3]]`), and `]]` past the last turn returns to the live bottom and resumes following (see [Usage → Turn navigation](usage.md#turn-navigation)).
- `dd` on a queued steer/follow-up message in the history buffer deletes just that message (from pi's queue too) and yanks its text into the unnamed register (see [Usage → Deleting queued messages](usage.md#deleting-queued-messages)).
- `gp` return to parent session when viewing a sub-session (see [Sessions → Sub-sessions](sessions.md#sub-sessions)).
- `T` inside the sub-session viewer float toggles the viewed session's todo list panel (see [Usage → In the sub-session viewer](usage.md#in-the-sub-session-viewer)).
- `dd` / `x` to remove an entry in the attachments buffer.
- The [diff review](diff-review.md) keys inside the diff tab.
- The `:PiDiff` session diff review: in the panel's file list, moving the cursor previews the file's diff, `<CR>`/`o` jumps to its first changed line, `<C-f>`/`<C-b>`/`<C-d>`/`<C-u>` scroll the diff on the right; in the diff area, `<CR>`/`o` jumps to the line under the cursor; `q` closes the whole review (see [Session diff review](diff-review.md#session-diff-review-pidiff)). When the panel was opened by [`pi.worktree_apply`](worktrees.md#applying-a-patch), an extra `a` applies the reviewed patch to the main checkout.
- The [sessions overview](sessions.md#sessions-overview-pisessions) keys inside the list, including `x` to close the sub-session under the cursor, the session's π tab, or every π tab of a worktree group (each scope asks first unless its `sessions_list.confirm_close_*` switch is off), `n` for a fresh session in the row's checkout and `N` to open the row's main checkout or pick/create one of its worktrees (both insert the new tab next to that checkout's worktree group instead of at the end of the tabline), and `S` to reorder the tabline into the list's order (same as `:PiSessionsSync`).
- The [background tasks](#background-tasks-panel-pitasks) panel keys inside the list.
- The [compactions timeline](#compactions-panel-picompactions) keys inside the list.
- The [Loops panel](#loops-panel-piloop) keys inside the list.
- The [Loop Console](#loop-console-piloop-console) keys inside the console float.
- The [Goal panel](#goal-panel-pigoal) keys inside the list, and the [Goal form](#goal-form-goal-edit-pigoal-edit) keys inside the form.
- The [Loop builder](#loop-builder-loop-piloop-form) keys inside the form.
- The [sub-session viewer](#sub-session-viewer) keys inside the read-only float (loop-round transcripts are read-only: `<CR>` only notifies and never promotes or rebinds the tab).

## Background tasks panel (`:PiTasks`)

`:PiTasks` lists the background bash tasks reported by the bg-tasks extension (see [Usage → Background tasks](usage.md#background-tasks)). All of these are **buffer-local** mappings on the shared tasks list buffer (filetype `pi-tasks`) — they only fire inside the tasks panel, never in your own buffers:

| Key | Action |
| --- | --- |
| `<CR>` / `o` | Open this task's output in a vsplit (cursor stays in the list) |
| `a` / `i` | Open the output and focus it |
| `p` | Preview the output live in a float (command + metadata header); press `p` again to close |
| `x` | Stop the task under the cursor (asks for confirmation, then SIGTERMs its process group and SIGKILLs it if it has not exited after 5 s) |
| `D` | Delete the task's log file from disk (asks for confirmation; finished tasks only — a running task is refused, stop it with `x` first) |
| `A` | Toggle between the current session's tasks (default) and all sessions' tasks |
| `R` | Redraw the list |
| `q` | Close the panel |
| `?` | Toggle a help overlay listing these keys |

The output and preview buffers are read-only (`pi-task-output` filetype) and carry a buffer-local `q` that closes their window.

## Compactions panel (`:PiCompactions`)

`:PiCompactions` lists every compaction of the current session, newest first (see [Usage → Compaction timeline](usage.md#compaction-timeline-picompactions)). All mappings are **buffer-local** on the shared list buffer (filetype `pi-compactions`):

| Key | Action |
| --- | --- |
| `<CR>` | Jump to this compaction's block in the chat history |
| `gp` | Show the full summary in a float |
| `d` | Diff this summary against the previous compaction |
| `y` | Copy the summary to the clipboard |
| `r` | Request a new compaction with this one's focus instructions |
| `q` | Close the panel |
| `?` | Toggle a help overlay listing these keys |

## Loops panel (`:PiLoop`)

`:PiLoop` with no arguments toggles the compact live **Loops** panel for the current tab's session (see [Usage → The Loops panel](usage.md#the-loops-panel)). All mappings are **buffer-local** on the shared list buffer (filetype `pi-loops`, normal mode only):

| Key | Action |
| --- | --- |
| `<CR>` | Open the [Loop Console](#loop-console-piloop-console) on the loop under the cursor |
| `o` | Open the loop's current/latest round in the read-only sub-session viewer (`[r` / `]r` then page to its older/newer rounds) |
| `a`, `i` | Close the panel, return to chat and type at the prompt's end |
| `<Space>`, `p` | Pause / resume the loop under the cursor |
| `e` | Run the loop under the cursor once now |
| `n` | New loop (interactive Loop Builder form) |
| `x` | Stop the loop under the cursor (confirms first; the current round continues) |
| `R` | Refresh the list |
| `q` | Close the panel |
| `?` | Toggle the help overlay listing these keys |

The current panel has no preview float: full task detail, the prompt and rounds live in the Loop Console (`:PiLoop console`).

## Loop Console (`:PiLoop console`)

`:PiLoop console` (or `<CR>` in the Loops panel, `gL` on a history loop card, `<CR>` on a loop row in `:PiSessions`) toggles the **Loop Console** task center, a centered float (filetype `pi-loop-console`) in normal mode only. All mappings are **buffer-local**:

| Key | Action |
| --- | --- |
| `q`, `<Esc>` | Close the console; in narrow detail view return to the task list instead |
| `<BS>` | In narrow detail view, return to the task list |
| `<CR>` | List (wide layout: the left column): select the task and move the cursor onto its first round row in the detail — the round list is where the next `j`/`k` picks. Never opens a preview. Narrow layout: the same, after drilling into the detail. Detail / round row: open that round in the read-only sub-session viewer |
| `o` | Open the selected round (current/latest when none is selected) read-only |
| `p` | Pause / resume the selected loop |
| `e` | Run the selected loop once now |
| `x` | Stop the selected loop (asks for confirmation; the current round continues) |
| `n` | New loop (interactive Loop Builder form) |
| `R` | Refresh the console from the current projection |
| `?`, `g?` | Toggle the help overlay |

The cursor selects the task (and the round row on a detail pane); group headings are skipped so one `j`/`k` moves between tasks. In a window at least 120 columns wide the list and detail render side by side, below that `q`/`<Esc>`/`<BS>` walk back to the list. `<CR>` on a task in the left column walks INTO the detail — it selects the task and drops the cursor on its first round row (the running round when there is one, else the newest) without opening anything, and tells you when that loop has no recorded rounds; `<CR>` on a round row opens it read-only, same as `o`. The selected task's highlight stays within the left list column and never tints the detail pane. Opening a round is read-only: it never revives or spawns a session.

## Goal panel (`:PiGoal`)

`:PiGoal` with no arguments toggles the Goal panel for the current tab's session (see
[Usage → Goal](usage.md#goal) and [UI → Goal](ui.md#goal-pigoal)). All mappings are **buffer-local**
on the shared panel buffer (filetype `pi-goal`):

| Key | Action |
| --- | --- |
| `<Space>` | Pause / resume the current goal |
| `e` | Open the Goal form (`/goal edit`) |
| `x` | Clear the goal (confirms first) |
| `q` | Close the panel |
| `<Esc>` | Close the panel |
| `?` | Toggle a help overlay listing these keys |

While the panel is empty (no goal), its empty state carries the dim
`PiPanelTitle` hint `? help · q close`; with a goal present there is no hint
line under the title.

## Goal form (`/goal edit`, `:PiGoal edit`)

`/goal edit`, `:PiGoal edit`, and `e` in the Goal panel open the Goal form (see
[Goal → Form](goal.md#form-goal-edit) and [Interface → Goal](ui.md#goal-pigoal)). All mappings are
**buffer-local** on the read-only form float (filetype `pi-goal-form`) and normal mode only:

| Key | Action |
| --- | --- |
| `j` / `k` | Move down / up between the rows, without wrapping |
| `<CR>` | Edit the selected field in an input dialog (multiline for Objective), or submit on the **Save goal** row |
| `s` | Submit the form |
| `q`, `<Esc>` | Cancel and close the form with no change to the goal |

## Loop builder (`/loop`, `:PiLoop form`)

Bare `/loop`, `:PiLoop form`, and `n` in the Loops panel open the Loop Builder form (see
[Usage → Loop Builder form](usage.md#loop-builder-form) and [Interface → Loop builder](ui.md#loop-builder-loop-piloop-form)).
All mappings are **buffer-local** on the read-only form float (filetype `pi-loop-form`) and normal
mode only:

| Key | Action |
| --- | --- |
| `j` / `k` | Move down / up between the visible fields and the **Start loop** row |
| `<CR>` | Edit the selected text field, open the select dialog for a choice field, or submit on the **Start loop** row |
| `s` | Submit the form and start the loop |
| `q`, `<Esc>` | Cancel and close the form with no side effects |

## Sub-session viewer

The read-only sub-session viewer float (`p` on a `:PiSessions` row, `o` in the Loops panel, `o`/`<CR>` in the Loop Console, or `:PiSubView`) binds its keys **buffer-local** in normal mode on the viewer's history buffer:

| Key | Action |
| --- | --- |
| `q`, `<Esc>` | Close the viewer |
| `<CR>` | On a sub-agent child: promote that child into the tab's chat. On a parent/tab row: jump to its tab's chat. On a loop-round transcript (read-only): notify only — never close, promote, revive or rebind the tab |
| `[r` / `]r` | Loop-round previews with more than one round: view the **older** / **newer** round in place (same float). Stops at either end instead of wrapping, and the title's left/right edges name the adjacent rounds (`‹ R1` … `R3 ›`) |
| `<Tab>` | Toggle the block under the cursor (startup, compaction, run, thinking or tool block) |
| `gf` | Open the file under the cursor |
| `T` | Toggle the viewed session's todo list panel |

`gp` in the history buffer returns from a sub-session view to its parent (see [Sessions → Sub-sessions](sessions.md#sub-sessions)).

## Ask float

The [ask](ask.md) questionnaire is the one π window with its own vim-style keymap set. Every key is **buffer-local** on the float (filetype `pi-ask`) and fires only while it has focus; the plugin binds nothing of them globally. The float is normal mode only — it refuses insert mode, so a stray `startinsert` cannot turn `j`/`k` into E21 errors.

| Key | Action |
| --- | --- |
| `j` / `k` | Move the cursor down / up one option |
| `l` / `h` | Next / previous question (multi-question asks) |
| `gg` / `G` | First / last option |
| `<CR>` | Confirm the cursored option and advance; on the last question, submit |
| `<Space>` | Toggle the cursored option on a multi-select question (same as `<CR>` on a single-select one) |
| `1`–`9` | Select the option at that position |
| `x` | Clear every selection of the current question |
| `i` | Answer the current question with free text |
| `ZZ` | Submit the whole questionnaire (asks first when a question is unanswered) |
| `<Esc>` / `ZQ` | Cancel the ask |
| `q` | Minimize the float without cancelling it: the request returns to the attention queue, the model keeps waiting, and `:PiAttention` reopens it with the answers given so far |
| `<C-w>c` / `:q` | Same as `q` (any other way of closing the float) |

Every key above except `1`–`9` is configurable through `ask.keys` (see [Configuration](configuration.md)); `1`–`9` are always bound.

## Key specs

Several config fields (`diff.keys`, `dialog.keys`, `prompt.keys.cycle_thinking`, `zen.keys`) accept a **key spec** instead of a plain string, so you can pin mappings to specific modes and bind multiple keys to the same action. A key spec is one of:

```lua
-- 1. A plain string — single mapping in the default modes for that field.
accept = "<Leader>da"

-- 2. A table with `.modes` — single mapping in the given modes.
accept = { "<C-CR>", modes = { "n", "i", "v" } }

-- 3. A list of the above — multiple keys bound to the same action.
accept = {
    "<Leader>da",
    { "<C-CR>", modes = { "n", "i", "v" } },
}
```

All three forms are accepted anywhere a key spec is expected. A table is interpreted as a single spec when it has a `.modes` field, and as a list of specs otherwise.

## Stable filetypes

Every π buffer gets a stable filetype, so you can target them from your own `FileType` autocmds:

| Filetype | Buffer |
| --- | --- |
| `pi-chat-history` | Chat history panel |
| `pi-chat-prompt` | Prompt panel |
| `pi-chat-attachments` | Attachments panel |
| `pi-dialog` | Input and info dialog floats (completion plugins can be disabled here without affecting the prompt) |
| `pi-ask` | The [ask](ask.md) questionnaire float (the model asking you multiple-choice questions) |
| `pi-sessions` | The [sessions overview](sessions.md#sessions-overview-pisessions) list |
| `pi-todo` | The [`:PiTodo` panel](usage.md#the-pitodo-panel) list |
| `pi-tasks` | The [background tasks](#background-tasks-panel-pitasks) panel (`:PiTasks`) |
| `pi-compactions` | The [compaction timeline](usage.md#compaction-timeline-picompactions) panel (`:PiCompactions`) |
| `pi-loops` | The [Loops panel](#loops-panel-piloop) list (`:PiLoop`) |
| `pi-loop-console` | The [Loop Console](#loop-console-piloop-console) task center float (`:PiLoop console`) |
| `pi-goal` | The [Goal panel](#goal-panel-pigoal) (`:PiGoal`) |
| `pi-goal-form` | The [Goal form](#goal-form-goal-edit-pigoal-edit) float (`/goal edit`, `:PiGoal edit`, `e` in the Goal panel) |
| `pi-loop-form` | The interactive [Loop builder](#loop-builder-loop-piloop-form) form float (bare `/loop`, `:PiLoop form`, `n` in the Loops panel) |
| `pi-diff-review` | The `:PiDiff` session diff review file list (left area of the panel) |

## Recommended extras

These are **not** defaults — a recipe you can copy and adapt. A `<C-g>` prefix cluster keeps every π action one key away without spending leader space, and stays buffer-local to π windows so it never shadows your own mappings:

```lua
-- Optional: a <C-g> prefix cluster, buffer-local to π windows.
local pi = require("pi")
local group = vim.api.nvim_create_augroup("pi-cg-keymaps", { clear = true })

vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = { "pi-chat-history", "pi-chat-prompt", "pi-chat-attachments" },
    callback = function(event)
        local function map(key, rhs, desc)
            vim.keymap.set({ "n", "i", "v" }, "<C-g>" .. key, rhs, {
                buffer = event.buf,
                desc = "π: " .. desc,
            })
        end

        map("s", "<Cmd>PiResume<CR>", "resume a past session")
        map("n", pi.new_session, "new session")
        map("m", pi.select_model, "select model")
        map("M", pi.select_model_all, "select model (all providers)")
        map("h", pi.focus_chat_history, "focus history")
        map("p", pi.focus_chat_prompt, "focus prompt")
        map("t", "<Cmd>PiTree<CR>", "session tree")
        map("c", "<Cmd>PiNewTab<CR>", "new tab")
        map("e", "<Cmd>PiSessions<CR>", "session list")
    end,
})
```

Because the mappings are buffer-local on the three chat filetypes, they work from the history, the prompt and the attachments panel alike — see [Stable filetypes](#stable-filetypes) if you want to target more buffers.

## Example setup

A reasonable starting point looks like this:

```lua
local pi = require("pi")

-- Global mappings — open / toggle / resume from anywhere.
vim.keymap.set({ "n", "v" }, "<Leader>pp", function() vim.cmd("Pi layout=side")  end, { desc = "Pi side"  })
vim.keymap.set({ "n", "v" }, "<Leader>pf", function() vim.cmd("Pi layout=float") end, { desc = "Pi float" })
vim.keymap.set({ "n", "v" }, "<Leader>pl", "<Cmd>PiToggleLayout<CR>",                 { desc = "Pi toggle layout" })
vim.keymap.set({ "n", "v" }, "<Leader>pc", "<Cmd>PiContinue<CR>",                     { desc = "Pi continue last session" })
vim.keymap.set({ "n", "v" }, "<Leader>pr", "<Cmd>PiResume<CR>",                       { desc = "Pi resume past session" })
vim.keymap.set({ "n", "v" }, "<Leader>pm", "<Cmd>PiSendMention<CR>",                  { desc = "Pi mention file/selection" })
vim.keymap.set({ "n", "v" }, "<Leader>pa", "<Cmd>PiAttention<CR>",                    { desc = "Pi open next attention request" })
vim.keymap.set({ "n", "v" }, "<Leader>pF", "<Cmd>PiFork<CR>",                       { desc = "Pi fork session from a past message" })
vim.keymap.set({ "n", "v" }, "<Leader>pC", "<Cmd>PiClone<CR>",                      { desc = "Pi clone session into a new file" })
```

The `<S-Up>` / `<S-Down>` mappings below are sort of placeholders — replace them with whatever keys you already use to move between windows in the rest of Neovim. The idea is that focus navigation inside π windows should match your normal buffer/window navigation, not introduce new conventions.

```lua
-- Buffer-local mappings inside π windows.
-- Filetypes: "pi-chat-history", "pi-chat-prompt", "pi-chat-attachments".
local group = vim.api.nvim_create_augroup("pi-keymaps", { clear = true })

local function map(buf, key, action, modes)
    vim.keymap.set(modes or { "n", "i", "v" }, key, action, { buffer = buf })
end

-- Shared across all π windows.
vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = { "pi-chat-history", "pi-chat-prompt", "pi-chat-attachments" },
    callback = function(event)
        map(event.buf, "<C-q>", "<Cmd>PiToggleChat<CR>")
        map(event.buf, "<M-c>", "<Cmd>PiAbort<CR>")
        map(event.buf, "<C-o>", pi.toggle_history_blocks)
    end,
})

-- History window: jump to prompt.
vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "pi-chat-history",
    callback = function(event)
        map(event.buf, "<S-Down>", pi.focus_chat_prompt)
    end,
})

-- Prompt window: navigation, scrolling, model & thinking, sessions, attachments.
vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "pi-chat-prompt",
    callback = function(event)
        -- focus
        map(event.buf, "<S-Up>",   pi.focus_chat_history)
        map(event.buf, "<S-Down>", pi.focus_chat_attachments)
        -- scroll history from the prompt
        map(event.buf, "<C-Up>",   function() pi.scroll_chat_history("up", 2) end)
        map(event.buf, "<C-Down>", function() pi.scroll_chat_history("down", 2) end)
        -- model & thinking
        map(event.buf, "<M-m>", pi.cycle_model)
        map(event.buf, "<M-M>", pi.select_model)
        map(event.buf, "<M-t>", pi.cycle_thinking_level) -- <Tab> does this by default
        map(event.buf, "<M-T>", pi.select_thinking_level)
        -- sessions & context
        map(event.buf, "<M-n>", pi.new_session)
        map(event.buf, "<M-x>", pi.compact)
        -- attachments
        map(event.buf, "<C-v>", pi.paste_image)
    end,
})

-- Attachments window: jump back to prompt, paste image.
vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "pi-chat-attachments",
    callback = function(event)
        map(event.buf, "<S-Up>", pi.focus_chat_prompt)
        map(event.buf, "<C-v>", pi.paste_image)
    end,
})
```
