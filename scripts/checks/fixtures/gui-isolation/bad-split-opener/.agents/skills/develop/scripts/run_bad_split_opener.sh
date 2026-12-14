#!/usr/bin/env bash
# Fixture: the chat command is assembled on one line and executed through RPC on
# the next, so a line-local matcher sees neither half and reports a clean driver
# that isolates nothing and never cleans up.
# Expected: 2 findings (isolation, cleanup) — the file-level opener fallback.
set -uo pipefail

RUN=/tmp/pi_gui_fixture
SOCK=$RUN.sock
PI_CMD="PiToggleChat"

nvim --headless --listen "$SOCK" >/dev/null 2>&1 &
nvim --server "$SOCK" --remote-expr "luaeval('vim.cmd(vim.g.pi_cmd)')" >/dev/null 2>&1

echo "booted"
