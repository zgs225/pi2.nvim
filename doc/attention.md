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
[Statusline](usage.md#built-in-components)). `state.kinds` maps each request kind
(`"confirm"`, `"diff"`, `"ask"`, `"select"`, `"input"`, `"editor"`) to its
pending count, so a statusline can badge what is waiting and not only how much.

The same state is what [terminal status](#terminal-status-osc-7501) reports to the
host terminal.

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

## Terminal status (OSC 7501)

π² reports its own state to the hosting terminal with the **Program Status Protocol, OSC 7501** (revision 0.4 — [spec](https://www.superlogical.com/rex/docs/build/program-status)). A terminal that implements it decides how to show the report — a tab indicator, an inbox of running programs, a desktop notification — and knows what the program is doing natively instead of guessing it from the window title or the screen contents. A terminal that does not know the sequence ignores it, so there is nothing to probe or configure per terminal; π² sends no capability probe, because the protocol makes one optional and Neovim cannot safely read a terminal reply out of its TUI input stream.

A report is one OSC 7501 sequence carrying the state, a kind, a message and the program name:

```text
ESC ] 7501 ; state=blocked:kind=permission:app=pi:msg=<base64> ESC \
```

### What is reported

One record per Neovim instance describes every session in it (no per-tab child records), and it is written edge-triggered and deduplicated — only a changed state produces a report, there is no heartbeat. `app` is repeated in every state report because each report replaces the record instead of patching it; the one exception is `clear`, which is `state=clear` alone — it removes the record and carries no `app`.

- **`blocked`** — any pending or active attention request: queued, on screen, or minimized/hidden (a hidden `ask` still stalls the model, so it still counts). `kind=permission` when a confirmation or a diff review is pending, otherwise `kind=question` (an `ask`, select, input or editor request). The message names the request: `Agent needs <label> — :PiAttention` for one, `Agent needs input (N pending) — :PiAttention` for several.
- **`working`** — any agent run in flight: streaming, compacting, retrying. This includes background sessions and sub-sessions, whose work is just as real as the tab you are looking at.
- **`error`** — a top-level session settled in error that you have not seen yet (`Agent failed`, or `Agent failed: <first line>` when the error has text).
- **`done`** — a top-level session finished normally and not yet seen: `Agent finished — waiting for your input`. It clears when you focus that chat/tab or start a new run.
- **`idle`** — live sessions with none of the above.
- **`clear`** — no live sessions left, or Neovim is exiting.

Priority is `blocked > error > done > working > idle`: a stalled request outranks a failure you have not read, which outranks a finished turn, which outranks work still running, which outranks an idle session. Hidden and minimized requests take part at full weight — the agent is blocked either way.

### Privacy and limits

The message is the only free text that leaves the editor. It is sanitized to a single line (control characters removed), base64-encoded, and truncated to the protocol's limit; nothing is read back from the terminal. If that is too much — a shared, recorded or streamed terminal — set `terminal_status.enabled = false`.

### tmux

Inside tmux the report has three layers, and which ones apply depends on the tmux version:

- **tmux 3.9+** (in development at the time of writing; 3.8a does not) parses OSC 7501 itself. It exposes the resulting state as pane-scoped format variables — `pane_program_state` (tmux's own names: `running`, `input`, `approval`, `done`, `error`), `pane_program_name` and `pane_program_message` — so a statusline can read them directly. π² always sends the raw report, so tmux sees it.
- **tmux 3.8 and older** drop an unknown OSC sequence. π² therefore also wraps the report (together with the WezTerm user vars, when those apply) in a tmux passthrough — `DCS tmux; … ST` — which requires `set -g allow-passthrough on` (off by default). Without it the wrapper is dropped and nothing breaks; the raw report is still there for a tmux that parses it.
- **Pane options** are the third layer and work on every version: when `$TMUX` is set, π² stores the same state in the pane options `@pi_status`, `@pi_kind`, `@pi_msg` and `@pi_app` — asynchronously, in one `tmux set-option -p` call, with the options emptied/unset on `clear` and removed synchronously when Neovim exits — so a statusline needs neither passthrough nor a new tmux. For example:

```tmux
set -g status-right '#{?#{@pi_status},π #{@pi_status}#{?#{@pi_kind}, · #{@pi_kind},}#{?#{@pi_msg}, · #{@pi_msg},} ,}#{host}'
```

That renders `π blocked · permission · Agent needs input (2 pending) — :PiAttention` followed by the host while a request waits, and just the host when the pane has no π session — the status half of the line clears to nothing rather than leaving a bare `π`. tmux's default `status-right-length` is 40 columns, which truncates a long message; raise it (e.g. `set -g status-right-length 120`) for the full line. On tmux 3.9+ you can use `#{pane_program_state}` instead, at the price of tmux's own state names.

### WezTerm

WezTerm does not parse OSC 7501 natively (as of December 2026; the request is open), so π² additionally emits OSC 1337 `SetUserVar=pi_status=…`, `pi_kind` and `pi_msg` when it detects WezTerm (`WEZTERM_PANE`, `WEZTERM_EXECUTABLE` or `TERM_PROGRAM=WezTerm`). WezTerm decodes the base64 for you: the `value` handed to `user-var-changed` is already plain text. `pi_kind` and `pi_msg` are sent as empty strings whenever they do not apply (a non-blocked state, or no message), and `pi_status` is `clear` when nothing is running, so a hook checks for both.

```lua
-- .wezterm.lua
local wezterm = require("wezterm")
local status = {}

wezterm.on("user-var-changed", function(window, pane, name, value)
    if not name:match("^pi_") then
        return -- leave other programs' user vars alone
    end
    status[name] = value -- values arrive base64-decoded
    if status.pi_status == "clear" then
        if window:active_tab() then
            window:active_tab():set_title("")
        end
        window:set_right_status("")
        return
    end
    local label = "π " .. (status.pi_status or "idle")
    for _, key in ipairs({ "pi_kind", "pi_msg" }) do
        if status[key] and status[key] ~= "" then
            label = label .. " · " .. status[key]
        end
    end
    if window:active_tab() then
        window:active_tab():set_title(label)
    end
    window:set_right_status(wezterm.format({ { Text = label } }))
end)
```

Inside tmux the user vars travel in the passthrough wrapper, so they need `allow-passthrough on` there.

### Nested terminal

Inside a Neovim `:terminal` (`$NVIM` / `$VIM_TERMINAL` set), π² skips the DCS passthrough wrapper — libvterm would otherwise print the wrapper as literal garbage — and still sends the raw report to the tmux around it.

### Configuration

All of it is on by default and lives under `terminal_status` in `setup()`: `enabled` (the whole feature), `app` (the `app=` identifier, default `"pi"`), `tmux` (pane options plus passthrough) and `wezterm` (`SetUserVar`). `enabled = false` turns it off entirely. There is no new `:Pi*` command, keymap, highlight group or Lua API for it.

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
