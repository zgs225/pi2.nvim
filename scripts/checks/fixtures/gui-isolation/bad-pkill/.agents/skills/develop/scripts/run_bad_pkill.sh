#!/usr/bin/env bash
# Fixture: isolates, resets and cleans up — then reaches for `pkill -f
# "nvim.*$SOCK"` anyway. That pattern is in this shell's own cmdline, so the
# pkill kills the cleanup mid-run (G16).
# Expected: 1 finding (the pkill -f line only).
set -uo pipefail

RUN=$(mktemp -d)
SOCK=$RUN/nvim.sock

export PI_CODING_AGENT_DIR="$RUN/agent"
rm -rf "$RUN/pidata"

nvim --headless --listen "$SOCK" >/dev/null 2>&1 &

cat >"$RUN/boot.lua" <<'LUA'
pcall(function() require("pi.prompt_history")._set_base_dir("/tmp/pi_gui_fixture/pidata") end)
pcall(vim.cmd, "Pi")
LUA

nvim --server "$SOCK" --remote-expr "execute(\"luafile $RUN/boot.lua\")" >/dev/null 2>&1

gui_cleanup "$RUN"
pkill -f "nvim.*$SOCK"
