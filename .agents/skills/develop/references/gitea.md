# Gitea issues — `gt` (gitea-cli)

**This repo's issue tracker lives exclusively on Gitea (`https://git.yuez.me/yuez/pi2.nvim`). GitHub is a public mirror only; do not open or leave personal development issues there. If one is accidentally created on GitHub, migrate it here and delete the GitHub copy (see the "Migrate from GitHub" row below).**

All issue interaction goes through **`gt`** — gitea-cli 2.3.0, installed system-wide at `/usr/bin/gt`; its config lives in `~/.config/gitea-cli/`. **Never hand-roll `curl` against the API** — labels and state must be set through `gt` so commands stay reproducible.

## Identity & auth

Gitea instance: `https://git.yuez.me`. Two identities are used, selected by how the process is launched.

### Human shell (`yuez`)

- Account: `yuez <i@yuez.me>`; SSH key: `yuez@devbook`.
- `gt` authenticates with the keyring token for `yuez` (`gt auth status` shows `yuez`).
- `~/.zshrc.local` sets only `GITEA_URL`; it no longer exports `GITEA_TOKEN`.

### Coding agent (`pi`) — `pi-bot`

Every standard launch path (pi2.nvim spawns `/home/yuez/.local/bin/pi-gitea-bot` via `cli.bin`; the standalone zsh `pi` function wraps it) injects an agent-only identity from `~/.config/pi/gitea-bot-env.sh`:

- **Git commits:** author/committer `pi-bot <pi-bot@yuez.me>` via `GIT_AUTHOR_*` / `GIT_COMMITTER_*` and `~/.config/pi/gitea-bot.gitconfig` (`user.name` / `user.email`).
- **Git SSH pushes/fetches:** `GIT_SSH_COMMAND` uses dedicated key `~/.ssh/id_ed25519_pi_bot` (authenticates as `pi-bot`); HTTPS to `git.yuez.me` uses helper `~/.local/bin/gitea-bot-credential` with the bot token.
- **Gitea API / `gt`:** `GITEA_TOKEN` (bot PAT, scopes `read:user,read:repository,write:issue`) plus `GITEA_INSTANCE_URL=https://git.yuez.me` makes `gt` act as `pi-bot` — non-admin, collaborator write **only** on `yuez/pi2.nvim`. In the agent environment, `gt auth status` shows an active environment-token row with blank username plus an inactive keyring row for `yuez`; all `gt` actions nevertheless use the env token (`gt api user` reports login `pi-bot`, non-admin), and issue create/comment/label/close appear as `pi-bot`.

**Agent rules:** never override the git author/committer (no `--author`, `-c user.name=...`, etc.), never unset or override these environment variables, never use `curl`, and never print tokens.

### `GITEA_TOKEN` pitfall

`gt` prefers an exported `GITEA_TOKEN` over the keyring and then requires the instance to be named:

```text
Error: GITEA_TOKEN requires GITEA_CLI_HOST or GITEA_INSTANCE_URL naming its instance
```

The agent environment sets `GITEA_TOKEN` **together with** `GITEA_INSTANCE_URL=https://git.yuez.me`, so `gt` works there. For manual human use, rely on the keyring or explicitly set `GITEA_INSTANCE_URL`:

```bash
env -u GITEA_TOKEN gt issue view 117 -R yuez/pi2.nvim   # keyring (human) -> yuez
export GITEA_INSTANCE_URL=https://git.yuez.me          # or keep using $GITEA_TOKEN
```

## Account & secret management

- `pi-bot` is a Gitea **Bot** account with email `pi-bot@yuez.me`.
- **chezmoi-managed (encrypted):** token env file `~/.config/pi/gitea-bot.env` and SSH key `~/.ssh/id_ed25519_pi_bot`.
- **chezmoi-managed:** `~/.config/pi/gitea-bot-env.sh`, `~/.config/pi/gitea-bot.gitconfig`, `~/.local/bin/pi-gitea-bot`, `~/.local/bin/gitea-bot-credential`, `~/.zsh/configs/98-pi.zsh`, and the `cli.bin` setting in `~/.config/nvim/lua/plugins/pi.lua`.
- To grant the agent write access on a new repo, add `pi-bot` as a collaborator with write permission in Gitea (currently only `yuez/pi2.nvim`).

## Repo discovery

**origin** in this repo is the GitHub mirror, so `gt` will not find the Gitea repo by itself — pass `-R yuez/pi2.nvim` (an inherited flag on every `gt issue` command). Multiline bodies come from a file (`-F body.md`, or `-F -` for stdin), never from shell quoting.

## Issue lifecycle cheat sheet

| Action | Command |
|--------|---------|
| Create | `gt issue create -R yuez/pi2.nvim -t "<title>" -F body.md -l original -l priority:low -l review:pending` |
| Migrate from GitHub | recreate here with the line above, then `gh issue delete --repo zgs225/pi2.nvim <gh-number> --yes` |
| List | `gt issue list -R yuez/pi2.nvim` (`-s all`, `-l label` to filter, `-L <n>` to limit) |
| Show one | `gt issue view -R yuez/pi2.nvim <index>` |
| Timeline | `gt issue timeline -R yuez/pi2.nvim <index>` |
| Comment (implementation notes) | `gt issue comment -R yuez/pi2.nvim <index> -F note.md` |
| Add a label (triage → approved) | `gt issue edit -R yuez/pi2.nvim <index> --add-label review:approved` |
| Swap labels | `gt issue edit -R yuez/pi2.nvim <index> --add-label pr:awaiting-review --remove-label review:pending` |
| Close | `gt issue close -R yuez/pi2.nvim <index>` (`-c "note"` comments first) |
| Reopen | `gt issue reopen -R yuez/pi2.nvim <index>` |

Notes: `-l` / `--add-label` take label **names** (no id mapping, and names must
exist in the repo — see `gt label list -R yuez/pi2.nvim`). `--dry-run` prints the
write requests without sending them, which is the cheapest way to check a
composite command.

## Conventions

- Issue **body is the spec** — never overwrite it (`gt issue edit -F` is for
  typos only). Implementation notes go in **comments**.
- Labels: type `original` (Neovim-specific feature) / `rpc` (pi RPC protocol),
  `priority:{high,medium,low}`, review gate `review:pending` → `review:approved` →
  `pr:awaiting-review` / `pr:changes-requested` / `pr:approved`.
