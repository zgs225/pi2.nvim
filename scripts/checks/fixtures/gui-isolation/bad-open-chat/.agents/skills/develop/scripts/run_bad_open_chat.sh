#!/usr/bin/env bash
# Fixture: a GUI driver shaped like the /tmp/pi_gui2 run scripts — it launches
# nvim, opens the chat and enters insert, with no isolation of any kind.
# Expected: 2 findings (no PI_CODING_AGENT_DIR/_set_base_dir, no gui_cleanup).
set -uo pipefail

SOCK=/tmp/pi_gui_fixture.sock
OUT=/tmp/pi_gui_fixture.out

nvim --headless --listen "$SOCK" >/dev/null 2>&1 &

poll_ready() {
  nvim --server "$SOCK" --remote-expr 'exists(":Pi")' >/dev/null 2>&1
}

runlua() {
  nvim --server "$SOCK" --remote-expr "execute(\"luafile $1\")" >/dev/null 2>&1
}

cat >/tmp/boot.lua <<'LUA'
pcall(vim.cmd, "Pi")
vim.cmd("startinsert")
LUA

runlua /tmp/boot.lua
echo "booted"
