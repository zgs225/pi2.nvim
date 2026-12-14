#!/usr/bin/env bash
# Fixture: the boot command is only *echoed* — a quoted `bash …/gui_boot.sh` that a
# substring match would credit as delegation — and the chat is then opened directly.
# Expected: 2 findings (isolation, cleanup): printing a command is not running it.
set -uo pipefail

RUN=/tmp/pi_gui_fixture
SOCK=$RUN.sock

echo "bash $RUN/gui_boot.sh   # would boot, if anyone ran it"
nvim --server "$SOCK" --remote-send ':Pi<CR>'

echo "booted"
