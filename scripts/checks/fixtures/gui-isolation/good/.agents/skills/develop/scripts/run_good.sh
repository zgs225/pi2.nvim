#!/usr/bin/env bash
# Fixture: the sanctioned run driver — the state dir is cleared every round, the
# boot (and its isolation) is delegated to gui_boot.sh, cleanup is per-pid, and the
# chat it opens beside the boot (`--remote-send ':Pi<CR>'`) is exempt BECAUSE of
# that delegation.
# Expected: 0 findings.
set -uo pipefail

RUN=$(mktemp -d)
SOCK=$RUN/nvim.sock
rm -rf "$RUN/pidata"

source "$(dirname "$0")/gui_boot.sh"

cat >"$RUN/step.lua" <<'LUA'
vim.cmd("startinsert")
LUA

nvim --server "$SOCK" --remote-expr "execute(\"luafile $RUN/step.lua\")" >/dev/null 2>&1
nvim --server "$SOCK" --remote-send ':Pi<CR>'

gui_cleanup "$RUN"
