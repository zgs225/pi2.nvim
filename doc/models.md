# Models & providers

Pick and switch models from inside Neovim. You do not need to edit any JSON to choose what π² runs
on: the model and the thinking level are two lines in `setup()`, and three commands change them
mid-session without restarting the chat or the engine.

> [!NOTE]
> This is the page that changes with your `pi` version. Everything under
> [The engine side](#the-engine-side) is the pi CLI's own configuration file format, not π²'s; treat
> the version floor table as the contract and the JSON snippets as examples.

## Configure in `setup()`

```lua
require("pi").setup({
    models = {
        -- Applied to the sessions π² starts: "provider/modelId" or a bare model id.
        default = "anthropic/claude-sonnet-4-6",

        -- Applied to the sessions π² starts: off | minimal | low | medium | high | xhigh | max.
        thinking = "high",

        -- The shortlist :PiCycleModel cycles through and :PiSelectModel lists first.
        cycle = {
            { match = "opus", latest = true },
            { match = "sonnet", latest = true },
            "gpt-5.3-codex",
        },
    },
})
```

Three keys, three jobs:

| Key | Type | Default | Effect |
| --- | --- | --- | --- |
| `default` | string | `nil` | The model a **new** session starts on, sent to the engine over RPC. `nil` leaves the choice to the engine |
| `thinking` | string | `nil` | The thinking level a **new** session starts on, sent over RPC. `nil` leaves it to the engine |
| `cycle` | entry list | `nil` | The list `:PiCycleModel` steps through and `:PiSelectModel` offers first. `nil` means "use the engine's own list" |

Two behaviours worth knowing:

- `default` and `thinking` are applied **when π² starts a session**, not retroactively. A session
  you resume (`:PiResume`, `:PiContinue`) keeps the model and thinking level stored in its own
  session file — that is the point of resuming — and the next `setup()` value only affects
  conversations started afterwards. The model is applied before the level (a level list belongs to a
  model), and the level is validated against the levels that model actually advertises: an unknown
  level warns and leaves the engine's default in place.
- When `cycle` is unset, cycling and the picker fall back to the engine's own model list and its
  resolved model scope, so `setup({})` is already usable on a working engine.

### Accepted shapes

`cycle` entries (resolved against the engine's current model list on every call):

```lua
models = {
    cycle = {
        -- 1. A string: exact model id, or the canonical "provider/modelId"
        --    form to pin an id that exists under several providers.
        "opencode-go/deepseek-v4-flash",

        -- 2. Exact match, first hit only (`latest` is ignored here).
        { match = "gpt-5.3-codex", exact = true },

        -- 3. Substring match (case-insensitive); every hit is included, in order.
        { match = "sonnet" },

        -- 4. Substring match resolved to the single newest id — provider ids
        --    usually end in a date suffix, so "sorts last" means "newest".
        { match = "opus", latest = true },
    },
}
```

An entry that matches nothing warns — `Configured model not found: <entry>` for the string form,
`No models matched "<entry>"` for the table form — and the rest of the list still works.

The older shorthand still works and means the same thing:

```lua
models = { "opus", { match = "sonnet", latest = true } } -- == { cycle = { ... } }
models = "gpt-5.3-codex"                                -- == { cycle = { "gpt-5.3-codex" } }
```

## Switching at runtime

| Key | Command | What it does |
| --- | --- | --- |
| `<leader>am` | `:PiSelectModel` | Picker over the curated layers: your `models.cycle` shortlist → the engine's model scope (`--models` / `enabledModels`) → every available model |
| `<leader>aM` | `:PiSelectModelAll` | Picker over **every** model the engine reports, ignoring both the shortlist and the scope |
| — | `:PiCycleModel` | Step to the next model — within the shortlist when one is configured, otherwise through the engine's own cycle |
| — | `:PiSelectThinking` | Picker with the thinking levels the **current model actually offers** |
| `<Tab>` (prompt) | `:PiCycleThinking` | Step to the next thinking level; in the prompt buffer insert and normal mode use `<Tab>` by default (`prompt.keys.cycle_thinking`, `false` disables) |
| — | `:PiToggleThinking` | Show or hide thinking blocks (view only — see [Interface](ui.md#thinking-blocks)) |

The two model entry keys come from `keymaps.*` and are registered at `setup()`; set a key to `false` to
bind nothing, `keymaps = { global = false }` to register none of them, or edit `keymaps.model` /
`keymaps.model_all` to move them. The thinking level has one default key: in the prompt buffer
`<Tab>` cycles the current model's thinking level in both insert and normal mode, replacing literal
`\t` insertion there. It is configured by `prompt.keys.cycle_thinking` — a [key spec](keymaps.md#key-specs)
(a string, `{ key, modes = … }`, or a list of those; `false` disables the mapping):

```lua
require("pi").setup({
    prompt = {
        keys = {
            cycle_thinking = "<Tab>", -- default: insert and normal mode
        },
    },
})
```

`:PiSelectThinking` has no default key — bind it if you want the picker on `{ "n", "i" }`:

```lua
vim.keymap.set({ "n", "i" }, "<M-T>", function() vim.cmd("PiSelectThinking") end, { desc = "π²: select thinking" })
```

Both are useful on the prompt buffer, where you spend the turn; see
[Keymaps](keymaps.md) for the buffer-local pattern.

Every switch applies immediately and persists for the current session, and each tab keeps its own
pin: picking a model in one tab does not change what another tab's *next* conversation starts on,
and a resumed session adopts the model stored in its file. In the statusline the `model` component
shows the active model — under the default `provider = "ambiguous"`, ambiguity detection attaches
an `@<alias>` suffix (`deepseek-flash@cpa`, or `@<alias>:<host>` for endpoint ambiguity) when the
same id is served by several providers/endpoints; `provider = "always"` attaches `@<alias>`
unconditionally without a host suffix, `"never"` keeps the bare id, and `provider_aliases`
shortens aliases. The suffix is soft-dropped on narrow windows — and the `thinking` component the
active level as its full lowercase word (`max`, `high`, `minimal`, `off`, …) — see
[Interface → Statusline](ui.md#statusline).

## The engine side

π² never manages credentials, and it never writes the engine's settings. Provider selection,
authentication, custom endpoints and the default model all live in the `pi` CLI's own files under
`~/.pi/agent/` (override the directory with `agent_dir`, or `$PI_CODING_AGENT_DIR`).

**`settings.json`** — the engine's own defaults, read by every frontend:

| Key | Values | π² reads it for |
| --- | --- | --- |
| `defaultProvider` | provider id | The model a new session starts on unless `models.default` says otherwise |
| `defaultModel` | model id | Same |
| `defaultThinkingLevel` | `"off"` … `"max"` | The thinking level a new session starts on unless `models.thinking` says otherwise |
| `enabledModels` | pattern list (`"anthropic/*"`, `"anthropic/*:high"`, …) | The model **scope** the `:PiSelectModel` picker mirrors, and what `:PiCycleModel` falls back to |

```json
{
  "defaultProvider": "anthropic",
  "defaultModel": "claude-sonnet-4-6",
  "defaultThinkingLevel": "high",
  "enabledModels": ["anthropic/*"]
}
```

The same scope can be given per invocation, without editing the file: `cli.args = { "--models",
"anthropic/*" }`. The scope and `models.cycle` are not interchangeable — globs express patterns and
can pin thinking levels per model, while `latest = true` has no glob equivalent — so scope
cross-frontend sets in the engine's settings and curate your editor-local shortlist in `setup()`.

**`models.json`** — custom providers and endpoints (Ollama, LM Studio, vLLM, a proxy, any
OpenAI-/Anthropic-/Google-compatible server). Each key under `providers` is a provider id; anything
that is not a built-in provider needs a `baseUrl` and an `api`:

```json
{
  "$schema": "https://pi.dev/schemas/models.schema.json",
  "providers": {
    "ollama": {
      "baseUrl": "http://localhost:11434/v1",
      "api": "openai-completions",
      "apiKey": "dummy",
      "models": [{ "id": "qwen3-coder", "name": "Qwen3 Coder", "reasoning": false }]
    }
  }
}
```

`apiKey` values may be a literal, `$NAME` / `${NAME}` environment interpolation, or the output of a
`!command`. A model whose `id` matches a built-in model replaces it. Thinking levels are offered per
model through `thinkingLevelMap` (`"xhigh"` and `"max"` only appear when the map gives them a
string), which is what `:PiSelectThinking` ultimately lists.

**Authentication** — either run `pi /login` once (credentials land in `~/.pi/agent/auth.json`) or
export the provider's usual environment variables. Environment variables must be visible to the
process Neovim spawned: if the agent works in a terminal but not in π², that is where to look.
Provider order of precedence is the CLI's: runtime `--api-key`, stored `auth.json`, the
`models.json` `apiKey`, then environment / ambient cloud credentials.

## Version compatibility

Features above the engine floor do not crash — they degrade, which is why each row names what you
lose. `:checkhealth pi` reports the resolved version against every floor below.

| Feature | Minimum `pi` | Without it |
| --- | --- | --- |
| π² core (RPC chat, tools, sessions) | **0.65.2** | Hard error in `:checkhealth pi`; older engines are not supported |
| Auto session titles (`title.*`) | 0.44.0 | Sessions stay unnamed and fall back to their first message — no crash |
| Vision fallback (`vision.model`) | 0.81.0 | Every image submission fast-fails with a `[pi-vision]` error and the prompt is restored |
| Model-scope mirroring (`--models` / `enabledModels`) | 0.83.0 | `:PiSelectModel` cannot mirror the scope; it falls back to your shortlist or all models |
| Background bash tasks (`:PiTasks`) | 0.85.1 | Sessions keep stock bash, `:PiTasks` stays empty, no `run_in_background` |
| Progress-update reminders (`extensions/progress-updates.ts`) | 0.87.0 | No transient tail reminders (they need the `context_with_system` hook); long runs stay one collapsed group until the final answer, while the static prompt guideline still applies |
| Compaction extension, ask tool | 1.6.0 | Stock compaction (no bounded file lists, no `[pi2 state]` snapshot), and ask questions degrade to a plain `vim.ui.select` per question |
| Goal (`/goal`, `:PiGoal`) | 1.10.0 | The extension fails to load: `/goal` and the Goal panel are unavailable — no crash |
| Last validated | **1.1.0** | Newer versions are reported as *not validated yet* — a warning, not a failure |

Run `pi --version` to check, and `:checkhealth pi` to see which floor each feature hits.

## Failure modes

| Message | What it means | Fix |
| --- | --- | --- |
| `No models available` | The engine answered the model query with an empty list: no provider is configured, or none of its credentials resolve | Configure a provider on the engine side (above) — `pi /login`, a `models.json` entry, or the provider's env vars — then `:PiSelectModelAll` to re-fetch |
| `Configured model not found: X` | A `models.cycle` **string** entry, or a bare-id `models.default`, matched no model in the engine's current list (renamed model, removed provider, typo) | `:PiSelectModelAll` to see the real ids, then fix the entry; the rest of the list keeps working |
| `Unknown thinking level "X" (available: …)` | `models.thinking` names a level the current model does not offer, so the new session keeps the engine's own level | Pick one of the listed levels (or use the `provider/modelId` form of `models.default` to choose the model the level has to match) |
| `No models matched "X"` | Same, for a `{ match = "X" }` table entry | Same |
| `No configured models matched available models` | The whole shortlist failed to resolve, so `:PiCycleModel` has nothing to step through | Fix the entries, or drop `cycle` to fall back to the engine's list |
| `Current model does not support thinking` | The engine rejected the thinking request: the model is not a reasoning model, or it does not offer the level you asked for | `:PiSelectThinking` lists the levels the current model actually offers; switch model, or drop `models.thinking` |
| `Failed to set model` | The engine returned an error for the switch (usually a provider whose credentials stopped resolving mid-session) | `:checkhealth pi`, then re-authenticate on the engine side |
| The picker offers a model that always errors | It is listed by `models.json` but its provider cannot authenticate, so it stays unavailable in practice | Fix that provider's `apiKey` / env var, or remove the entry |

Two informational messages are not failures: `Only one model available` (the engine reports a single
model, so there is nothing to cycle) and `Only one model in list` (your shortlist resolved to one
entry).

For anything that is not model-related — a run that never answers, a session that will not resume —
see [Troubleshooting](troubleshooting.md). Installation and first-run checks are in
[Getting started](getting-started.md); the full option reference is
[Configuration](configuration.md).
