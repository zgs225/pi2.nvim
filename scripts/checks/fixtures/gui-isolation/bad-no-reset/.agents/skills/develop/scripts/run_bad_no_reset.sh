#!/usr/bin/env bash
# Fixture: both halves of the isolation are present, but the state dir is used
# without being cleared first — the second round inherits the first round's draft.
# Expected: 1 finding (no `rm -rf` / `mktemp -d` at or above the first use).
set -uo pipefail

RUN=/tmp/pi_gui_fixture
SOCK=$RUN.sock

runlua() {
  nvim --server "$SOCK" --remote-expr "execute(\"luafile $1\")" >/dev/null 2>&1
}

cat >"$RUN.isolate.lua" <<'LUA'
vim.env.PI_CODING_AGENT_DIR = "/tmp/pi_gui_fixture/agent"
require("pi.prompt_history")._set_base_dir("/tmp/pi_gui_fixture/pidata")
LUA

runlua "$RUN.isolate.lua"
echo "isolated"
