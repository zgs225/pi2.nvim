#!/usr/bin/env bash
# gui_run_template.sh — the copyable skeleton for a REAL GUI verification run.
#
# MANUAL script, NOT CI. It needs a graphical session it can drive: WezTerm +
# Xvfb (or `GUI_DISPLAY=:0` for the legacy real-WM path), xdotool and maim. It
# also needs an installed/lazy-able pi2.nvim, so it never runs in `make test`.
# Copy it into $RUN (or next to the harness), keep the boot line, replace the
# smoke block with your scenario, and keep `summary || exit 1` as the last line.
#
# What it demonstrates (the minimum a run must prove before its own assertions
# can be trusted):
#   1. rpc_alive            — the socket answers at all (A1: a dead RPC used to
#                             hand back the PREVIOUS round's value)
#   2. hermetic             — this instance cannot write the real ~/.pi or the
#                             real prompt-history dir (isolation is a runtime
#                             fact, not a promise in the launcher)
#   3. real keys            — `@lua/pi/` typed through xdotool, then the blink
#                             menu read through the WINDOW-gated observer, so a
#                             stale menu buffer cannot pass for a drawn menu
#   4. one screenshot       — pixels for the human review, `SHOTS_FAIL=0`
#   5. summary              — exit code is the verdict (zero assertions and a
#                             failed shot are both red)
#
# Usage:
#   RUN=/tmp/pi_gui_template bash .agents/skills/develop/scripts/gui_run_template.sh
#   GUI_KEEP=1 RUN=... bash ...          # keep the instance for poking around
#   GUI_DISPLAY=:0 RUN=... bash ...      # legacy: on the user's own screen
set -u

RUN=${RUN:-/tmp/pi_gui_template}
export RUN
HARNESS_DIR=${HARNESS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
export HARNESS_DIR

# The boot entry sources gui_harness.sh (q/runlua/send/type_text/check/wait_for/
# shot/summary), launches nvim when $RUN.WIN is missing, isolates the instance
# and opens exactly ONE chat. Every step is a bounded poll; a failure names the
# step and this exits nonzero.
if ! source "$HARNESS_DIR/gui_boot.sh"; then
    echo "gui_run_template: boot failed — fix the FAILED step above before asserting anything" >&2
    exit 1
fi

echo
echo "=== template: boot assertions ==="
check "rpc alive" "$(q '1+1')" "2"
check "hermetic" "$(q 'GUI.env.hermetic_ok() and "true" or GUI.env.hermetic().why')" "true"

# The prompt keeps the previous round's draft by design, so reset it explicitly.
# Programmatic (no `<C-u>`): a key would go to whatever window has focus.
runlua <<'LUA'
GUI.prompt.clear()
LUA

echo
echo "=== template: blink menu for @lua/pi/ ==="
# Real keys through the OS: the popup is drawn by blink, and only a real
# keystroke proves the keymap/omnifunc path works (a `set_lines` call would paint
# the same pixels without going through the product at all).
type_text "@lua/pi/"

if ! wait_for 'GUI.menu.lines() ~= nil and #GUI.menu.lines() >= 1' 40; then
    check "blink menu drawn for @lua/pi/" "no menu after typing" ">= 1 drawn row"
else
    rows=$(q '(function()
        local lines = GUI.menu.lines()
        if not lines then return "no menu" end
        if #lines < 3 then return "rows=" .. #lines end
        return "true"
    end)()')
    check "blink menu has >= 3 drawn rows" "$rows" "true"
fi

# One RPC round trip for the whole frame: the menu labels that were drawn, the
# icon rows, whether the first row is a directory — evidence for the report.
echo "--- GUI.menu.snapshot() ---"
q 'GUI.dump(GUI.menu.snapshot())'
echo

shot 01-blink-menu

echo
echo "=== template: end of run ==="
check "still hermetic at the end" "$(q 'GUI.env.hermetic_ok() and "true" or GUI.env.hermetic().why')" "true"
q 'GUI.dump(GUI.errors())' | sed 's/^/degraded observers: /'
echo

# Exit code is the verdict: a failed screenshot or zero assertions is red.
summary || exit 1
