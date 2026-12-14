#!/usr/bin/env bash
# Launch a FRESH, ISOLATED pi.nvim GUI test instance.
#
# DEFAULT — private display: a throwaway Xvfb server. Nothing appears on the
# user's screen, no i3 workspace is switched and no window takes focus, so a
# verification run cannot steal the keyboard/mouse from whatever the user is
# doing. wezterm renders through llvmpipe there (expect harmless DRI3/Vulkan
# fallback warnings in $RUN.wezterm.log) and maim screenshots that display.
#
# GUI_DISPLAY=:0 — legacy path: a dedicated, full-screen WezTerm on its own i3
# workspace in the user's real session. Opt into it only when the behaviour
# under test depends on the real WM/compositor (focus events, fullscreen,
# multi-monitor); it steals focus for the length of the run.
#
# Usage:  RUN=/tmp/my_run bash gui_launch.sh [extra nvim args]
#   Private (default): nothing to configure.
#   Legacy:            GUI_DISPLAY=:0 RUN=/tmp/my_run bash gui_launch.sh
# Writes: $RUN.display (X display, read by gui_harness.sh), $RUN.WIN, $RUN.pids
set -u
RUN=${RUN:-/tmp/pi_dev_test}
SOCK=${SOCK:-$RUN.sock}
WIN_FILE=$RUN.WIN
PID_FILE=$RUN.pids
DISP_FILE=$RUN.display
COLUMNS_ARG=${GUI_COLS:-190}
ROWS_ARG=${GUI_ROWS:-46}

# Kill a previous instance launched by THIS harness. By pid only: a
# `pkill -f <pattern>` also matches the invoking shell when the pattern is in
# its own cmdline (G16), and a broad pattern kills the user's own terminals.
if [ -f "$PID_FILE" ]; then
  for p in $(cat "$PID_FILE"); do kill "$p" 2>/dev/null; done
  sleep 1
  for p in $(cat "$PID_FILE"); do kill -9 "$p" 2>/dev/null; done
fi
if [ -S "$SOCK" ]; then
  SPID=$(lsof -t "$SOCK" 2>/dev/null | head -1)
  [ -n "$SPID" ] && kill "$SPID" 2>/dev/null
fi
sleep 0.5
rm -f "$SOCK" "$WIN_FILE" "$PID_FILE"
: >"$PID_FILE"

if [ -n "${GUI_DISPLAY:-}" ]; then
  # ---------------------------------------------------------------- legacy --
  export DISPLAY=$GUI_DISPLAY
  echo "$DISPLAY" >"$DISP_FILE"

  OLDWIN=$(cat "$WIN_FILE" 2>/dev/null)
  [ -n "$OLDWIN" ] && xdotool windowkill "$OLDWIN" 2>/dev/null

  # Remember the user's workspace to restore later.
  i3-msg -t get_workspaces 2>/dev/null \
    | python3 -c "import sys,json; ws=[w['name'] for w in json.load(sys.stdin) if w['focused']]; print(ws[0] if ws else '1')" \
    >"$RUN.user_ws"
  TEST_WS=${TEST_WS:-9}
  i3-msg "workspace $TEST_WS" >/dev/null 2>&1
  sleep 0.3

  BEFORE=$(wmctrl -l | awk '{print $1}' | sort)
  wezterm start --always-new-process -- nvim --listen "$SOCK" "$@" &
  echo $! >>"$PID_FILE"

  for _ in $(seq 1 60); do [ -S "$SOCK" ] && break; sleep 0.25; done
  for _ in $(seq 1 60); do
    AFTER=$(wmctrl -l | awk '{print $1}' | sort)
    NEW=$(comm -13 <(echo "$BEFORE") <(echo "$AFTER") | head -1)
    [ -n "$NEW" ] && { echo "$NEW" >"$WIN_FILE"; break; }
    sleep 0.25
  done
else
  # ------------------------------------------------- default: private Xvfb --
  N=97
  while [ -e "/tmp/.X11-unix/X$N" ] && [ "$N" -lt 140 ]; do N=$((N + 1)); done
  Xvfb ":$N" -screen 0 1920x1080x24 -nolisten tcp >"$RUN.xvfb.log" 2>&1 &
  echo $! >>"$PID_FILE"
  export DISPLAY=:$N
  echo "$DISPLAY" >"$DISP_FILE"
  for _ in $(seq 1 40); do xdpyinfo >/dev/null 2>&1 && break; sleep 0.25; done

  # --cwd: WezTerm starts the program in its own default cwd ($HOME), NOT the
  # caller's, so a worktree/`PI_DEV_DIR` run must pass it explicitly.
  wezterm --config "initial_cols=$COLUMNS_ARG" --config "initial_rows=$ROWS_ARG" \
    start --always-new-process --cwd "$PWD" -- nvim --listen "$SOCK" "$@" \
    >"$RUN.wezterm.log" 2>&1 &
  echo $! >>"$PID_FILE"

  for _ in $(seq 1 80); do [ -S "$SOCK" ] && break; sleep 0.25; done
  # No WM here, so wmctrl has no client list: the first mapped child of the
  # root window is ours.
  for _ in $(seq 1 60); do
    NEW=$(xwininfo -root -children 2>/dev/null | awk '/^ +0x[0-9a-f]+ /{print $1; exit}')
    [ -n "$NEW" ] && { echo "$NEW" >"$WIN_FILE"; break; }
    sleep 0.25
  done
fi

# Record the nvim pid too, so cleanup can never miss it.
NPID=$(lsof -t "$SOCK" 2>/dev/null | head -1)
[ -n "$NPID" ] && echo "$NPID" >>"$PID_FILE"

for _ in $(seq 1 60); do
  nvim --server "$SOCK" --remote-expr '1' >/dev/null 2>&1 && break
  sleep 0.25
done

WIN=$(cat "$WIN_FILE" 2>/dev/null)
echo "RUN=$RUN  DISPLAY=$DISPLAY  WIN=$WIN  nvim=$NPID"
echo "RPC buf=$(nvim --server "$SOCK" --remote-expr 'luaeval("vim.api.nvim_buf_get_name(0)")' 2>/dev/null)"
xwininfo -id "$WIN" 2>/dev/null | grep -E "Width|Height" | sed 's/^/  /'
if [ -z "${GUI_DISPLAY:-}" ]; then
  echo "  private display: nothing on the user's screen; cleanup = kill $(tr '\n' ' ' <"$PID_FILE")"
fi
