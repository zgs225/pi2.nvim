#!/usr/bin/env bash
# Tear down ONLY the pi.nvim GUI test instance started by gui_launch.sh.
#
# Primary path: the pids gui_launch.sh recorded in $RUN.pids (Xvfb, wezterm-gui,
# the nvim on the socket). Killing by pid cannot hit the user's processes.
#
# Fallback (an older launch, or a lost pid file): the test socket path is a
# perfect discriminator in the cmdline. We capture pids with pgrep and kill them
# in a SECOND step on purpose: a `pgrep -f "<pattern>"` runs inside a
# command-substitution shell whose own cmdline *contains the pattern text*, so
# pgrep lists that shell too — but that shell exits the instant the substitution
# completes, so killing its (now-dead) pid is a harmless no-op. Do NOT replace
# this with `pkill -f`: pkill delivers the signal synchronously and would kill
# the very shell executing the pkill, aborting the script (G16). The same trap
# bites `pkill -f "Xvfb :99"` typed into a shell whose own cmdline has that
# string, which is why the launcher records pids instead.
#
# This file's own cmdline is `bash .../gui_cleanup.sh` (no socket string), so it
# cannot match itself.
set -u
RUN=${RUN:-/tmp/pi_dev_test}
SOCK=${SOCK:-$RUN.sock}
F=$SOCK # the discriminator string

PIDS=$(cat "$RUN.pids" 2>/dev/null | tr '\n' ' ')
if [ -n "$(echo "${PIDS:-}" | tr -d ' ')" ]; then
  echo "pids from $RUN.pids: [$PIDS]"
  kill $PIDS 2>/dev/null
  sleep 1
  for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
fi

WTPIDS=$(pgrep -f "wezterm-gui.*$F" 2>/dev/null | tr '\n' ' ')
NVPIDS=$(pgrep -f "nvim.*$F" 2>/dev/null | tr '\n' ' ')
echo "leftover test wezterm-gui: [$WTPIDS]  test nvim: [$NVPIDS]"

ALL="$WTPIDS $NVPIDS"
if [ -n "$(echo "$ALL" | tr -d ' ')" ]; then
  kill $ALL 2>/dev/null
  sleep 2
  SURV="$(pgrep -f "wezterm-gui.*$F" 2>/dev/null) $(pgrep -f "nvim.*$F" 2>/dev/null)"
  [ -n "$(echo "$SURV" | tr -d ' ')" ] && kill -9 $SURV 2>/dev/null
fi
sleep 0.5
rm -f "$SOCK" "$RUN.WIN" "$RUN.pids"
echo "cleanup done (user wezterm/nvim untouched)"
