#!/usr/bin/env bash
# gui_harness_selftest.sh — prove the GUI harness can FAIL (B1, Gitea #141).
#
# The GUI harness is the thing that decides whether a pixel run is green, so it
# needs negative controls of its own: `shot()` that only checks file size passes
# a torn frame, `q()` that replays last round's value passes a dead editor, and
# `summary()` that ignores "nothing ran" passes an empty run. This script drives
# the REAL harness (not a copy) with stub `nvim`/`maim`/`screencapture` in a
# throwaway PATH: no X server, no editor, no network, no fixtures.
#
# Stub contracts (all read at call time, so one stub serves every run):
#   nvim  STUB_RPC_MODE=ok|fail|no-write
#         ok        evaluate the `RESULT = ...` line from the luafile'd cmd file
#                   and write its value to that file's sibling `.out`
#         fail      exit 1, write nothing          (editor died / socket gone)
#         no-write  exit 0, write nothing          (accepted the call, did nothing)
#   maim  STUB_MAIM_MODE=ok|stable|error|small|flip
#         ok/stable identical >=20000B payload, error exit 1, small 100B,
#         flip a different payload on every call (a frame still being drawn)
#   screencapture  same knobs (macOS harness)
#
# Run via `make gui-selftest`, or directly: bash .agents/skills/develop/scripts/gui_harness_selftest.sh
# Exit 0 only when every scenario behaves as the contract says.

set -u

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pi-gui-selftest.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

BIN=$TMP/bin
SCEN=$TMP/scenarios
mkdir -p "$BIN" "$SCEN"
ST_FAIL=0
ST_SCENARIOS=0

# --- stub tools -------------------------------------------------------------

cat > "$BIN/nvim" <<'STUB'
#!/usr/bin/env bash
# stub nvim: an RPC peer without an editor. STUB_RPC_MODE=ok|fail|no-write.
_stub_eval() { # the subset of Lua a harness assertion actually asks for
  local e="$1" s
  case "$e" in
    \'*\') s=${e#\'}; s=${s%\'}; printf '%s' "$s" ;;
    \"*\") s=${e#\"}; s=${s%\"}; printf '%s' "$s" ;;
    [0-9]*)
      if printf '%s' "$e" | grep -Eq '^[0-9]+[[:space:]]*[-+][[:space:]]*[0-9]+[[:space:]]*$'; then
        awk "BEGIN{printf \"%d\", $e}"
      else
        printf '%s' "$e"
      fi
      ;;
    *) printf '%s' "$e" ;;
  esac
}

expr=""
while [ $# -gt 0 ]; do
  case "$1" in
    --remote-expr) expr="$2"; shift 2 ;;
    *) shift ;;
  esac
done

case "${STUB_RPC_MODE:-ok}" in
  fail) exit 1 ;;
  no-write) exit 0 ;;
  ok) ;;
  *) echo "stub nvim: bad STUB_RPC_MODE" >&2; exit 2 ;;
esac

# The luafile path travels inside the expression; the harness keeps its result
# in <run>.out next to <run>.cmd.lua, so derive it instead of reading env.
cmd=$(printf '%s' "$expr" | sed -n 's/.*luafile \(.*\)").*/\1/p')
[ -z "$cmd" ] && exit 0 # e.g. the forced `redraw!` in shot()
out=${cmd%.cmd.lua}.out
val=ok # runlua's sentinel: no RESULT line, but the editor did answer
line=$(sed -n 's/^RESULT = //p' "$cmd" 2>/dev/null | head -1)
[ -n "$line" ] && val=$(_stub_eval "$line")
printf '%s' "$val" > "$out"
STUB

_stub_capture() { # shared body of the maim/screencapture stubs
  cat <<'STUB'
#!/usr/bin/env bash
# stub capture tool: STUB_MAIM_MODE=ok|stable|error|small|flip
out="${!#}"
case "${STUB_MAIM_MODE:-ok}" in
  ok|stable) head -c 20000 /dev/zero > "$out" ;;
  error) exit 1 ;;
  small) head -c 100 /dev/zero > "$out" ;;
  flip)
    printf '%s' "$RANDOM$RANDOM$RANDOM$$" > "$out"
    head -c 20000 /dev/zero >> "$out"
    ;;
  *) echo "stub capture: bad STUB_MAIM_MODE" >&2; exit 2 ;;
esac
exit 0
STUB
}
_stub_capture > "$BIN/maim"
_stub_capture > "$BIN/screencapture"
chmod +x "$BIN/nvim" "$BIN/maim" "$BIN/screencapture"

# --- scenario plumbing ------------------------------------------------------

HARNESS=${HARNESS:-$HERE/gui_harness.sh}
export HARNESS

# run_h <run-name> <scenario-script> [ENV=VAL ...]: source the REAL harness in a
# child shell whose PATH has the stubs first, then run one scenario script.
# Prints everything the harness said; the exit status is the scenario's.
run_h() {
  local name="$1" script="$2"; shift 2
  env RUN="$TMP/$name" SOCK="$TMP/$name/stub.sock" WIN=123 \
    GUI_SKIP_WINDOW_CHECK=1 GUI_FRAME_MS=1 \
    MAIM_BIN="$BIN/maim" SCREENCAPTURE_BIN="$BIN/screencapture" \
    PATH="$BIN:$PATH" PI_GUI_EXPECT_FAIL= ALLOW_ZERO_ASSERTIONS= \
    HARNESS="$HARNESS" SCRIPT="$script" "$@" \
    bash -c 'source "$HARNESS"; source "$SCRIPT"'
}

scenario() { # scenario <n> <label> <verdict 0=ok> <detail>
  ST_SCENARIOS=$((ST_SCENARIOS + 1))
  if [ "$3" -eq 0 ]; then
    printf '[ok] scenario %s: %s\n' "$1" "$2"
  else
    printf '[FAIL] scenario %s: %s — %s\n' "$1" "$2" "$4"
    ST_FAIL=1
  fi
}

has() { printf '%s' "$1" | grep -qF -- "$2"; }

# --- scenarios --------------------------------------------------------------

# 1. A healthy run is green: RPC answers, one assertion passes.
cat > "$SCEN/s1.sh" <<'SH'
rpc_alive || exit 1
q '1+1' > /dev/null
check "one" 1 1
summary
SH
s1() {
  local out rc
  out=$(run_h s1 "$SCEN/s1.sh" 2>&1); rc=$?
  if [ $rc -eq 0 ] && has "$out" "PASS=1" && has "$out" "CHECKS=1"; then
    scenario 1 "healthy run is green (PASS=1, exit 0)" 0
  else
    scenario 1 "healthy run is green (PASS=1, exit 0)" 1 "rc=$rc out=[$out]"
  fi
}

# 2. A first success must not be replayed when the editor dies (A1).
cat > "$SCEN/s2.sh" <<'SH'
check "sanity" 1 1
first=$(q '"A"')
echo "FIRST=[$first]"
export STUB_RPC_MODE=fail
second=$(q '"A"')
echo "SECOND=[$second]"
summary
SH
s2() {
  local out rc
  out=$(run_h s2 "$SCEN/s2.sh" 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "FIRST=[A]" && has "$out" "SECOND=[]" \
    && ! has "$out" "SECOND=[A]" && has "$out" "RPC_FAIL=1" \
    && has "$out" "[RPC DEAD]" && has "$out" "rc=1"; then
    scenario 2 "dead RPC yields EMPTY, not last round's value (RPC_FAIL=1, exit 1)" 0
  else
    scenario 2 "dead RPC yields EMPTY, not last round's value (RPC_FAIL=1, exit 1)" 1 "rc=$rc out=[$out]"
  fi
}

# 3. Zero assertions is red, not "nothing failed".
cat > "$SCEN/s3.sh" <<'SH'
summary
SH
s3() {
  local out rc
  out=$(run_h s3 "$SCEN/s3.sh" 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "0 assertions"; then
    scenario 3 "0 assertions is red (exit 1)" 0
  else
    scenario 3 "0 assertions is red (exit 1)" 1 "rc=$rc out=[$out]"
  fi
}

# 4. A wait timeout is counted, not just returned.
cat > "$SCEN/s4.sh" <<'SH'
wait_for 'false' 2
echo "WAIT_RC=$?"
check "sanity" 1 1
summary
SH
s4() {
  local out rc
  out=$(run_h s4 "$SCEN/s4.sh" 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "WAIT_RC=1" && has "$out" "WAITS_FAIL=1"; then
    scenario 4 "wait_for timeout counts WAITS_FAIL=1 and exits 1" 0
  else
    scenario 4 "wait_for timeout counts WAITS_FAIL=1 and exits 1" 1 "rc=$rc out=[$out]"
  fi
}

# 5. A capture error is fatal.
cat > "$SCEN/s5.sh" <<'SH'
shot bad
echo "SHOT_RC=$?"
check "sanity" 1 1
summary
SH
s5() {
  local out rc
  out=$(run_h s5 "$SCEN/s5.sh" STUB_MAIM_MODE=error 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "SHOT_RC=1" && has "$out" "SHOTS_FAIL=1" && has "$out" "maim errored"; then
    scenario 5 "maim error => SHOTS_FAIL=1, exit 1 ('maim errored')" 0
  else
    scenario 5 "maim error => SHOTS_FAIL=1, exit 1 ('maim errored')" 1 "rc=$rc out=[$out]"
  fi
}

# 6. A blank (tiny) capture is fatal even though the tool succeeded.
cat > "$SCEN/s6.sh" <<'SH'
shot blank
echo "SHOT_RC=$?"
check "sanity" 1 1
summary
SH
s6() {
  local out rc
  out=$(run_h s6 "$SCEN/s6.sh" STUB_MAIM_MODE=small 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "SHOTS_FAIL=1" && has "$out" "looks blank"; then
    scenario 6 "100B capture => SHOTS_FAIL=1, exit 1" 0
  else
    scenario 6 "100B capture => SHOTS_FAIL=1, exit 1" 1 "rc=$rc out=[$out]"
  fi
}

# 7. A frame that changes between captures is rejected after retries (A3).
cat > "$SCEN/s7.sh" <<'SH'
shot torn
echo "SHOT_RC=$?"
check "sanity" 1 1
summary
SH
s7() {
  local out rc
  out=$(run_h s7 "$SCEN/s7.sh" STUB_MAIM_MODE=flip 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "SHOTS_FAIL=1" && has "$out" "unstable"; then
    scenario 7 "unstable frame => SHOTS_FAIL=1, exit 1, WARN 'unstable'" 0
  else
    scenario 7 "unstable frame => SHOTS_FAIL=1, exit 1, WARN 'unstable'" 1 "rc=$rc out=[$out]"
  fi
}

# 8. A stable frame is accepted, lands in $SHOTDIR, and leaves no temp files.
cat > "$SCEN/s8.sh" <<'SH'
shot pic
echo "SHOT_RC=$?"
check "sanity" 1 1
summary
SH
s8() {
  local out rc
  out=$(run_h s8 "$SCEN/s8.sh" STUB_MAIM_MODE=stable 2>&1); rc=$?
  if [ $rc -eq 0 ] && has "$out" "SHOT_RC=0" && has "$out" "SHOTS_OK=1" \
    && [ -f "$TMP/s8/shots/pic.png" ] && [ -z "$(find "$TMP/s8/shots" -name '.*.png' -print -quit)" ]; then
    scenario 8 "stable frame => SHOTS_OK=1, exit 0, pic.png in place" 0
  else
    scenario 8 "stable frame => SHOTS_OK=1, exit 0, pic.png in place" 1 "rc=$rc out=[$out]"
  fi
}

# 9. A negative control that PASSES is itself a failure (B2).
cat > "$SCEN/s9.sh" <<'SH'
check X 1 1
summary
SH
s9() {
  local out rc
  out=$(run_h s9 "$SCEN/s9.sh" PI_GUI_EXPECT_FAIL=X 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "cannot fail"; then
    scenario 9 "negative control that passes => red ('cannot fail')" 0
  else
    scenario 9 "negative control that passes => red ('cannot fail')" 1 "rc=$rc out=[$out]"
  fi
}

# 10. A negative control that never ran is a typo, not a proven negative.
cat > "$SCEN/s10.sh" <<'SH'
check other 1 1
summary
SH
s10() {
  local out rc
  out=$(run_h s10 "$SCEN/s10.sh" PI_GUI_EXPECT_FAIL=Y 2>&1); rc=$?
  if [ $rc -ne 0 ] && has "$out" "unconsumed"; then
    scenario 10 "unconsumed negative control => red ('unconsumed')" 0
  else
    scenario 10 "unconsumed negative control => red ('unconsumed')" 1 "rc=$rc out=[$out]"
  fi
}

# 11. rpc_alive must go red when the editor does not answer.
cat > "$SCEN/s11.sh" <<'SH'
rpc_alive
echo "ALIVE_RC=$?"
SH
s11() {
  local out rc
  out=$(run_h s11 "$SCEN/s11.sh" STUB_RPC_MODE=fail 2>&1); rc=$?
  if has "$out" "ALIVE_RC=1"; then
    scenario 11 "rpc_alive against a dead RPC => nonzero" 0
  else
    scenario 11 "rpc_alive against a dead RPC => nonzero" 1 "rc=$rc out=[$out]"
  fi
}

# 12. A negative control that FIRES proves the assertion can fail — and the
#     run must still be red (exit 3), because the control was what made it red.
cat > "$SCEN/s12.sh" <<'SH'
check neg 1 2
summary
SH
s12() {
  local out rc
  out=$(run_h s12 "$SCEN/s12.sh" PI_GUI_EXPECT_FAIL=neg 2>&1); rc=$?
  if [ "$rc" -eq 3 ] && has "$out" "PASS-NEG" && has "$out" "RED by design"; then
    scenario 12 "fired negative control => exit 3, 'PASS-NEG' + 'RED by design'" 0
  else
    scenario 12 "fired negative control => exit 3, 'PASS-NEG' + 'RED by design'" 1 "rc=$rc out=[$out]"
  fi
}

# --- driver -----------------------------------------------------------------

SYNTAX_ERRORS=0
for f in "$HERE/gui_harness.sh" "$HERE/macos/gui_harness.sh" "$HERE/gui_boot.sh" \
         "$HERE/gui_run_template.sh" "$HERE/gui_fixtures.sh"; do
  if bash -n "$f" 2>/dev/null; then
    printf '[ok] syntax: %s\n' "${f#"$HERE"/}"
  else
    printf '[FAIL] syntax: %s\n' "${f#"$HERE"/}"
    SYNTAX_ERRORS=1
  fi
done

case "$(uname -s)" in
  Linux)
    # The Linux harness is the one under test here; the macOS one is covered by
    # a stub `screencapture` only where the platform tools it drives exist.
    HARNESS=${HARNESS:-$HERE/gui_harness.sh}
    export HARNESS
    s1; s2; s3; s4; s5; s6; s7; s8; s9; s10; s11; s12
    printf '[skip] macOS scenarios (not Linux)\n'
    ;;
  *)
    HARNESS=${HARNESS:-$HERE/macos/gui_harness.sh}
    export HARNESS
    s1; s2; s3; s4; s5; s6; s7; s8; s9; s10; s11; s12
    printf '[skip] Linux scenarios (not macOS)\n'
    ;;
esac

echo "=================================="
if [ "$ST_FAIL" -ne 0 ] || [ "$SYNTAX_ERRORS" -ne 0 ]; then
  echo "gui-selftest: FAILED — the harness can report a green that is not one"
  exit 1
fi
echo "gui-selftest: all $ST_SCENARIOS scenarios behaved as specified"
exit 0
