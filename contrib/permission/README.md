# Diff-review permission extension

`index.ts` is a self-contained ~115-line pi extension that intercepts every `edit` and `write` tool call and routes
it through π²'s two-way diff review before the file is written. π² has no permission system of its
own and does not intercept edits by default: without an extension like this one the agent writes
directly, and `:PiDiff` reviews the changes afterwards.

## Install

From a checkout of this repository:

```sh
mkdir -p ~/.pi/agent/extensions/permission && cp contrib/permission/index.ts ~/.pi/agent/extensions/permission/index.ts
```

Start π² again; the next `edit`/`write` opens the review. pi loads every `index.ts` under
`~/.pi/agent/extensions/<name>/` — no config entry, no `setup()` change, nothing to enable.

## Disable

`rm -rf ~/.pi/agent/extensions/permission` and restart the session. Edits then apply directly again.

## What the extension does with each answer

- **Accept** from the π² review pane (`<Leader>da` or `:w` on the right pane): π² has already
  written the file, so the extension blocks the tool call (`block: true`, "already applied") to stop
  π²'s engine writing it a second time, and clears the resulting `isError` flag so the agent does not
  treat an accepted edit as a failure.
- **Accept with modifications**: same as above, but the reason carries the user's edited content so
  the agent sees the final file state.
- **Reject** (`<Leader>dr`): the file is left untouched and the turn is aborted. If the rejection
  carries review notes, the tool call is still blocked but the turn continues, so the agent can
  address the notes.
- **No UI** (`ctx.hasUI` false): every edit is blocked with a `[rejected]` reason.

Review notes attached in the diff pane are appended to the reason as `Review notes:` lines, so they
reach the model as part of the tool result.

Full protocol, keymaps and the `:PiDiff` alternative: [`doc/diff-review.md`](../../doc/diff-review.md).
