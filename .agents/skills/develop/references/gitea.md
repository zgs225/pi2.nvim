# Gitea issues — `gt` (gitea-cli)

**This repo's issue tracker lives exclusively on Gitea (`https://git.yuez.me/yuez/pi2.nvim`). GitHub is a public mirror only; do not open or leave personal development issues there. If one is accidentally created on GitHub, migrate it here and delete the GitHub copy (see the "Migrate from GitHub" row below).**

All issue interaction goes through **`gt`** — gitea-cli 2.3.0, installed system-wide at `/usr/bin/gt`; its config lives in `~/.config/gitea-cli/`. **Never hand-roll `curl` against the API** — labels and state must be set through `gt` so commands stay reproducible.

## Identity & auth

Gitea instance: `https://git.yuez.me`. Two identities are used, selected by how the process is launched.

### Human shell (`yuez`)

- Account: `yuez <i@yuez.me>`; SSH key: `yuez@devbook`.
- `gt` authenticates with the keyring token for `yuez` (`gt auth status` shows `yuez`).
- `~/.gitconfig` keeps the human identity `yuez <i@yuez.me>` and is not modified; agent identity is injected only into agent process trees through wrappers / `agent-git-exec`, never sourced into interactive shells.
- `~/.zshrc.local` sets only `GITEA_URL`; it no longer exports `GITEA_TOKEN`.

### Coding agents — `pi-bot`

All primary coding-agent entry points launch through the shared **fail-closed** helper `~/.local/bin/agent-git-exec` (environment loaded from `~/.config/pi/gitea-bot-env.sh`), which injects the agent-only identity into every agent process tree:

- **pi:** zsh `pi` function, pi2.nvim (`cli.bin`), i3 dropdown, and the bare `pi` wrapper (`~/.local/bin/pi`).
- **opencode:** shell wrapper (`~/.local/bin/opencode`) and the explicit Neovim wrapper.
- **dsh:** wrapper (`~/.local/bin/dsh`) and zsh function.
- Cursor and `claude` are not included (and `claude` is currently not installed).

The injected environment keeps `GIT_CONFIG_GLOBAL` (pointing at `~/.config/pi/gitea-bot.gitconfig`), `GIT_AUTHOR_NAME/EMAIL`, `GIT_COMMITTER_NAME/EMAIL`, and `GITEA_*`. It no longer sets `GIT_SSH_COMMAND`; the env file also unsets any inherited `GIT_SSH_COMMAND` / `GIT_SSH`.

- **Git commits:** author/committer `pi-bot <pi-bot@yuez.me>` via env vars and `~/.config/pi/gitea-bot.gitconfig` (`user.name` / `user.email`).
- **Git SSH pushes/fetches:** `~/.config/pi/gitea-bot.gitconfig` sets `core.sshCommand = ssh -F ~/.config/pi/gitea-bot.ssh_config`. That dedicated SSH config includes `~/.ssh/config` and overrides only `git.yuez.me` to use `~/.ssh/id_ed25519_pi_bot` with `IdentitiesOnly`; other hosts such as GitHub keep the human SSH configuration. HTTPS to `git.yuez.me` uses helper `~/.local/bin/gitea-bot-credential` with the bot token.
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
- **chezmoi-managed:** `~/.config/pi/gitea-bot-env.sh`, `~/.config/pi/gitea-bot.gitconfig`, `~/.config/pi/gitea-bot.ssh_config`, `~/.local/bin/agent-git-exec`, `~/.local/bin/pi`, `~/.local/bin/opencode`, `~/.local/bin/dsh`, `~/.local/bin/pi-gitea-bot`, `~/.local/bin/gitea-bot-credential`, `~/.zsh/configs/98-pi.zsh`, `~/.zsh/configs/99-agent-git.zsh`, `~/.config/nvim/lua/plugins/pi.lua` (including its `cli.bin` setting), `~/.config/nvim/lua/plugins/opencode.lua`, and `~/.config/i3/scripts/pi-dropdown.sh`.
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
