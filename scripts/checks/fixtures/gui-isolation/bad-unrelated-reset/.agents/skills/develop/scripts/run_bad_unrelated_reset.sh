#!/usr/bin/env bash
# Fixture: `mktemp -d` creates an unrelated temp dir, so the prompt-history dir
# ($RUN/pidata) is never cleared and the second round inherits the first round's
# draft. A reset that does not name the dir does not reset it.
# Expected: 1 finding (the unrelated reset does not count).
set -uo pipefail

RUN=/tmp/pi_gui_fixture
TMP=$(mktemp -d)
SOCK=$RUN.sock

cat >"$RUN.isolate.lua" <<'LUA'
vim.env.PI_CODING_AGENT_DIR = "/tmp/pi_gui_fixture/agent"
require("pi.prompt_history")._set_base_dir("/tmp/pi_gui_fixture/pidata")
LUA

nvim --server "$SOCK" --remote-expr "execute(\"luafile $RUN.isolate.lua\")" >/dev/null 2>&1
echo "isolated into $TMP"
