# Attention & dialogs

Extensions can ask the user for input mid-turn — selects, confirms, free-form text, multi-line editors, the [ask tool](ask.md)'s questionnaire, and the [diff review](diff-review.md) are all different flavors of the same thing under the hood: an `extension_ui_request` that blocks the agent until the user responds. pi2.nvim calls these **attention requests**, and they share a single queue and UI surface.

## Immediate vs queued

When a request arrives, pi2.nvim decides between showing it immediately and queueing it:

- **Immediate** — when the foreground dialog slot is free and the request is eligible: a blocking [`ask`](ask.md) request for the current tab is dispatched right away, even if you are in another window or have draft text: the model is stalled until it is answered. Every other kind needs the current tab's π prompt focused _and_ draft-free, and is dispatched right away when that holds. This is the common case while you're actively working with the agent: confirmations, selects, and diffs just pop up as soon as they're needed.
- **Queued** — otherwise: another blocking dialog is already on screen, you're editing another file, you have draft text in the prompt, you're in a different tab, or the session is running detached in the background while viewing a sub-session. The request is added to a per-session queue, an attention indicator lights up in the statusline, and a notification appears so you don't lose track of it. The agent stays blocked on that request regardless. Requests for detached background sessions survive tab detachment as long as their backend process is running.

A queued `ask` does not wait for you to find the prompt: it opens as soon as its own tab is the one on screen and the foreground slot is free — **including when you come back** to a tab that was blocked while you were in another one. The other kinds keep the prompt-focus gate described below, so a diff or a select never pops over a window you are typing in.

**One foreground dialog at a time, globally.** At most one blocking attention dialog (including a diff review) is on screen across the editor: a dialog showing in one tab blocks another tab's request from opening, and a request that would otherwise open immediately queues when the slot is already occupied (for example two selects from concurrent tool calls in one turn). When the shown dialog is answered, closed, cancelled or times out, the next eligible queued request **auto-advances**: the oldest visible request in the same tab first, then the globally oldest visible request across tabs, switching to its tab when needed. Minimized requests (hidden `ask` floats, closed with `q`/`:q`) are skipped by auto-open and auto-advance and stay queued until you reopen them with `:PiAttention`. When a session is aborted (including an aborted settle) or its process exits, the dialog that session is currently showing is **silently closed** — no answer or cancelled response is sent for it, and it is not minimized back into the queue — its queued requests are cancelled (each receives a `cancelled: true` response so the backend can unwind), and the single foreground slot is freed so another session's queued request can auto-advance. An open questionnaire also **keeps the keyboard**: the session switch that focuses the prompt right after the tab was entered (`:PiSessions` `<CR>`, `:PiSubSwitch`) no longer pulls the cursor out of an unanswered float — it would have been visible and unable to receive keys at the same time.

Queued requests can be opened on demand with:

- `:PiAttention` — open the oldest queued request across all tabs, switching to its tab if attached.
- `pi.attention()` — same thing from Lua.

Both are no-ops when there's nothing queued or while another blocking dialog already holds the foreground slot.

## Auto-open on prompt focus

By default (`attention.auto_open_on_prompt_focus = true`), simply focusing the π prompt with an empty draft pulls the next queued request for the current tab automatically.

Requests you dismissed without answering (a minimized [ask](ask.md) float, closed with `q` or `:q` — it keeps its draft, so reopening restores the answers already given) are skipped by auto-open and auto-advance on purpose: they stay in the queue — the agent is still blocked on them — but do not pop back up until you run `:PiAttention`. This matches the mental model of "the prompt is the place where the agent talks to you" — when you show up at the prompt ready to interact, π dispatches whatever's pending.

Disable this if you prefer to control the timing manually:

```lua
require("pi").setup({
    attention = {
        auto_open_on_prompt_focus = false,
    },
})
```

With auto-open disabled, you drain the queue explicitly with `:PiAttention`.

## Completion notification

`attention.notify_on_completion` (default `true`) shows an info notification when the agent finishes a turn **and you are not already looking at π**:

> Agent finished - waiting for your input

It does **not** fire when:

- history is being replayed (parent ↔ sub-session switch, compaction rebuild, `:PiTree` reload, resume)
- this tab's chat has focus (history, prompt, or attachments)
- the `:PiSessions` list has focus

Handy if you are working on something else — another buffer, or another agent in a neighbor tab — and want a heads-up when this one is done. Disable with `attention.notify_on_completion = false`.

## Querying the queue

A few Lua functions let you inspect the attention state without opening anything — useful for custom statuslines, tabline indicators, or extension widgets:

```lua
local pi = require("pi")

pi.attention_count()         -- pending requests for the current tab
pi.attention_count(tab_id)   -- pending requests for a specific tab
pi.attention_total()         -- pending requests across all tabs
pi.has_attention()           -- boolean shortcut for the current tab
pi.attention_state()         -- full state snapshot
```

The snapshot carries a minimized breakdown as well, so a custom statusline can
tell "not opened yet" from "the user put it aside": `state.hidden_count` is the
minimized share of `state.total_count`, and `state.tabs[tab].hidden` is that tab's
own share. Both count as pending, because the model is still blocked — the built-in
`attention` component uses the difference to swap its icon (see
[Statusline](usage.md#built-in-components)).

pi2.nvim also fires a `User` autocmd when a new request is added to the queue:

```lua
vim.api.nvim_create_autocmd("User", {
    pattern = "PiAttentionRequested",
    callback = function(event)
        local data = event.data
        -- data.tab (nil for detached background sessions), data.kind ("diff"|"select"|"confirm"|"input"|"editor"|"ask"),
        -- data.tab_count, data.total_count
    end,
})
```

The built-in `attention` statusline component already uses this state — see [Statusline](usage.md#statusline) for its icon/counter options.

## Dialog UI

Selects and confirms render through `vim.ui.select`, so they appear in whatever picker you have configured (telescope's `ui-select` extension, snacks.nvim, the built-in picker, …). A dialog backed by `vim.ui.select` cannot be force-dismissed visually when its session ends — π marks the request closed and ignores a later answer, but the picker may stay on screen until you close it; the built-in ask float, input dialogs and diff review close immediately. The one exception is the model's questionnaire, which pi2.nvim renders itself as the [ask float](ask.md) (kind `ask`) rather than through `vim.ui.select`. Every call passes a stable `kind` — `pi-thinking-level`, `pi-model`, `pi-resume-session`, `pi-diff-note`, `pi-extension-select`, `pi-confirm`, or plain `pi-select` — which picker backends can use for per-source customization. Inputs and editors are custom floating windows with the `pi-dialog` filetype. Style and keys for the floats live under `dialog` in `setup()`:

```lua
require("pi").setup({
    dialog = {
        border = "rounded",
        -- Max size: fraction (<1) of editor, or columns/lines (>=1).
        max_width = 0.8,
        max_height = 0.8,
        keys = {
            -- Additional keys, on top of the built-in defaults below.
            -- See the Key specs section for the format.
            confirm = { { "<C-CR>", modes = { "n", "i" } } },
            cancel = nil,
        },
    },
})
```

Input and info dialogs come with a base set of keybindings; `dialog.keys` adds to them rather than replacing them:

| Action | Built-in keys | What it does |
| --- | --- | --- |
| `confirm` | `<CR>` (normal + insert) | Submit the value / close the info dialog |
| `cancel` | `<Esc>`, `q` (normal) | Dismiss without responding (extension sees a cancellation) |

Anything you add under `dialog.keys.<action>` is bound in addition to the built-ins, so you can keep the defaults and just add your preferred shortcuts on top. See [Key specs](keymaps.md#key-specs) for the accepted formats.
