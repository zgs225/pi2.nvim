#!/usr/bin/env bash
# GUI automation harness for pi.nvim, macOS variant. `source` it from your run
# script. Drives a real WezTerm+nvim window (started by gui_launch.sh) by
# injecting input as TERMINAL BYTES via `wezterm cli send-text`, queries state
# over the nvim RPC socket as ground truth, and screenshots with screencapture.
#
# The RPC side (q/qlua/runlua/find_buf/check/wait_for/normal/...) is identical
# to the Linux harness — only input (send/type_text) and output (shot) differ:
#
#   * send/type_text write the same byte stream a real keypress would produce
#     (Esc=\x1b, Up=\x1b[A, ctrl+g=\x07) straight into the test pane's pty via
#     the instance's own mux socket (WEZTERM_UNIX_SOCKET=gui-sock-<pid>). For
#     nvim — which consumes bytes, not OS key events — this exercises the same
#     real keybindings, but is IMMUNE to macOS focus problems (fullscreen-Space
#     bounce, G28) and needs NO Accessibility permission. What it deliberately
#     does NOT cover is WezTerm's key→byte translation, which is not our code.
#     --no-paste is mandatory: nvim enables bracketed paste, and a paste-wrapped
#     leader sequence would insert as text instead of firing mappings.
#   * shot uses `screencapture -x -o -l <CGWindowID>`: renders the window even
#     occluded/unfocused/on another Space, but REQUIRES the Screen Recording
#     permission for the terminal running the script. Denied => launch found
#     no CGWindowID and shot SKIPs with a loud message instead of silently
#     passing (G27).
#
# All paths derive from $RUN so one variable wires everything:
#   RUN=/tmp/my_run bash run.sh
# Override WIN/PANE/WSOCK/SOCK/SHOTDIR via environment when not using the
# standard gui_launch.sh state files.
#
# End every run script with `summary || exit 1`. summary returns nonzero when
# ANY of these is nonzero: FAIL (assertions), WAITS_FAIL (wait_for timeouts),
# RPC_FAIL (the editor stopped answering — a stale value can never be reported
# as the current one, A1), SHOTS_FAIL (no pixels, G27), or when ZERO assertions
# ran — a run that asserts nothing is green about nothing. `PASS>0` is the
# floor; a pixel-only probe opts out explicitly with `ALLOW_ZERO_ASSERTIONS=1`
# and then must still have `SHOTS_OK>0`. A run that takes zero screenshots but
# does assert is still green: only a FAILED shot is fatal.
#
# Negative controls (B2): set PI_GUI_EXPECT_FAIL to a comma-separated list of
# assertion names that MUST fail. A listed name that passes is itself a FAIL
# ("this assertion cannot fail"), and a listed name that never ran is a FAIL
# ("unconsumed" — a typo would otherwise look like a proven negative).
#
# WHY each helper looks the way it does (see references/gotchas.md / testing.md):
#   * Lua is executed by writing it to a file and :luafile-ing it over RPC
#     (qlua/runlua) — this dodges shell-quoting hell entirely. `q` is the
#     one-liner convenience (single-quote the expr).
#   * every RPC deletes $OUT first: a dead editor (socket gone, Lua error before
#     the write, nvim crashed) then yields an EMPTY value, never the PREVIOUS
#     round's value dressed up as this round's (A1).
#   * `normal` sends Esc until mode is normal/visual: the prompt auto-enters
#     insert mode, so any leader/normal key needs this first (G12).
#   * `shot` forces a redraw and requires TWO identical captures: a frontend can
#     be a frame behind, so "screencapture succeeded" is not "this is the
#     product's state" (A3). The >20000B floor alone cannot see that.
#   * `type_text` first focuses the prompt and enters insert via RPC: byte
#     injection produces no OS focus events, so the layout's focus autocmds
#     never fire and the prompt would stay in normal mode.
#   * This file's own cmdline is clean (no test feature string), so sourcing it
#     is safe; keep cleanup/observation in files too (G16).

# WTPID / WIN / PANE / WSOCK are read LAZILY at use time (with an exported
# override winning), never cached at source time: a run script that sources
# this harness BEFORE gui_launch.sh must still see the files launch creates.
RUN=${RUN:-/tmp/pi_dev_test}
SOCK=${SOCK:-$RUN.sock}
SHOTDIR=${SHOTDIR:-$RUN/shots}
CMD=${RUN}.cmd.lua
OUT=${RUN}.out
mkdir -p "$SHOTDIR"

# Overridable binaries/settings. Read at CALL time (never cached), so a run
# script may set them after sourcing this file; B1's stubs rely on that.
NVIM_BIN=${NVIM_BIN:-nvim}
SCREENCAPTURE_BIN=${SCREENCAPTURE_BIN:-screencapture}
GUI_FRAME_MS=${GUI_FRAME_MS:-80}
GUI_SHOT_RETRIES=${GUI_SHOT_RETRIES:-3}
GUI_RPC_TIMEOUT=${GUI_RPC_TIMEOUT:-20}

# The Lua observer library (gui_lib.lua) lives next to the Linux harness.
GUI_LIB=${GUI_LIB:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/gui_lib.lua}
GUI_LIB_VERSION=${GUI_LIB_VERSION:-1}

PASS=0; FAIL=0; SHOTS_OK=0; SHOTS_FAIL=0
CHECKS=0; WAITS_FAIL=0; RPC_FAIL=0
CONSUMED_EXPECT=""
# RPC_FAIL must survive a subshell: `q` is almost always called as
# `$(q '...')`, and a counter bumped in there is thrown away with the child.
# The log is the source of truth; summary() folds it back in (max of the two,
# so a call made in the current shell is not double counted).
RPC_FAIL_LOG=${RUN}.rpcfail
: > "$RPC_FAIL_LOG"

# _state VARNAME BASENAME: exported VARNAME if non-empty, else the launch file.
# `${!1:-}`: indirect expansion with a default, safe under the caller's `set -u`.
_state() { local v="${!1:-}"; [ -n "$v" ] && printf '%s' "$v" || cat "$RUN.$2" 2>/dev/null; }

# _rpc <cmd...>: run one RPC call with a wall-clock cap when the platform has
# timeout(1) (GNU coreutils; macOS needs gtimeout). A hung client — the classic
# `hit-enter` prompt left by an erroring --remote-send — otherwise blocks every
# later call with no failing assertion at all. GUI_RPC_TIMEOUT=0 disables the cap.
_rpc() {
  local cap="${GUI_RPC_TIMEOUT:-20}" t
  if [ "$cap" -gt 0 ]; then
    t=$(command -v timeout || command -v gtimeout || true)
    if [ -n "$t" ]; then "$t" "$cap" "$@"; return $?; fi
  fi
  "$@"
}

_exec() {
  # A1: drop last round's answer FIRST. A failed/absent RPC can then only be
  # reported as empty ("we do not know"), never as a stale green.
  rm -f "$OUT" 2>/dev/null
  _rpc "$NVIM_BIN" --server "$SOCK" --remote-expr 'execute("luafile '"$CMD"'")' >/dev/null 2>&1
  local rc=$?
  if [ ! -f "$OUT" ]; then
    echo "[RPC DEAD] server=$SOCK rc=$rc — the editor did not answer" >&2
    RPC_FAIL=$((RPC_FAIL + 1))
    printf '%s rc=%s\n' "$SOCK" "$rc" >> "$RPC_FAIL_LOG" 2>/dev/null || true
  fi
  return $rc
}

# q '<lua-expr>': evaluate one expression, print its value. Single-quote it.
q() {
  printf 'RESULT = %s\n' "$1" > "$CMD"
  printf 'local __f=io.open("%s","w") __f:write(tostring(RESULT)) __f:close()\n' "$OUT" >> "$CMD"
  _exec; cat "$OUT" 2>/dev/null
}

# runlua: read lua from a QUOTED heredoc, run for side effects. The sentinel
# write is appended so the same "did the editor answer" check covers it: a
# runlua whose body errored leaves no $OUT file and is reported (not silent).
runlua() {
  cat > "$CMD"
  printf 'local __f=io.open("%s","w") __f:write("ok") __f:close()\n' "$OUT" >> "$CMD"
  _exec
}

# qlua: read lua from a QUOTED heredoc that sets RESULT, print RESULT.
qlua() {
  cat > "$CMD"
  printf 'local __f=io.open("%s","w") __f:write(tostring(RESULT)) __f:close()\n' "$OUT" >> "$CMD"
  _exec; cat "$OUT" 2>/dev/null
}

# find_buf <filetype>: bufnr of first buffer with that filetype, else -1.
find_buf() {
  cat > "$CMD" <<LUA
local ft, r = "$1", -1
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[b].filetype == ft then r = b; break end
end
RESULT = r
LUA
  printf 'local __f=io.open("%s","w") __f:write(tostring(RESULT)) __f:close()\n' "$OUT" >> "$CMD"
  _exec; cat "$OUT" 2>/dev/null
}

# rpc_alive: the editor answers at all (the first check of every run script).
# Nonzero means every assertion that follows is meaningless, not "no data".
rpc_alive() {
  if [ "$(q '1+1')" = "2" ]; then return 0; fi
  echo "[RPC DEAD] rpc_alive: $SOCK did not answer 1+1 — the run is void" >&2
  return 1
}

# --- macOS input: terminal bytes via wezterm cli ---------------------------

_send_bytes() {
  local wsock pane
  wsock=$(_state WSOCK WSOCK); pane=$(_state PANE PANE)
  WEZTERM_UNIX_SOCKET=$wsock wezterm cli send-text --pane-id "$pane" --no-paste -- "$1"
}

# The byte stream a real keypress produces. Accepts: named keys (Escape/
# Return/Tab/Space/BSpace/Delete/Up/Down/Left/Right), punctuation aliases
# (comma/period/slash), a single character, or `ctrl+<letter>` / `ctrl+<arrow>`.
_key_bytes() {
  local k="$1"
  case "$k" in
    Escape|Esc) printf '\033' ;;
    Return|Enter) printf '\r' ;;
    Tab) printf '\t' ;;
    Space|space) printf ' ' ;;
    BSpace|Backspace) printf '\177' ;;
    Delete) printf '\033[3~' ;;
    Up) printf '\033[A' ;; Down) printf '\033[B' ;;
    Left) printf '\033[D' ;; Right) printf '\033[C' ;;
    comma) printf ',' ;; period) printf '.' ;; slash) printf '/' ;;
    ctrl+*)
      local c="${k#ctrl+}"
      if [ "${#c}" -eq 1 ]; then
        # control byte = ord(char) & 0x1f (ctrl+g -> \x07, ctrl+p -> \x10)
        printf "\\$(printf '%03o' $(( $(printf '%d' "'$c") & 31 )))"
      else
        case "$c" in
          Up) printf '\033[1;5A' ;; Down) printf '\033[1;5B' ;;
          Left) printf '\033[1;5D' ;; Right) printf '\033[1;5C' ;;
          *) echo "send: unknown 'ctrl+$c'" >&2; return 1 ;;
        esac
      fi
      ;;
    *)
      if [ "${#k}" -eq 1 ]; then printf '%s' "$k"
      else echo "send: unknown key '$k'" >&2; return 1; fi
      ;;
  esac
}

send() {
  local k
  for k in "$@"; do _send_bytes "$(_key_bytes "$k")"; sleep 0.05; done
  sleep 0.4
}

# Byte injection produces no OS focus events, so the layout's focus/insert
# autocmds never run: focus the prompt and enter insert explicitly before
# typing. The KEYS UNDER TEST still travel as terminal bytes.
focus_prompt() {
  runlua <<'LUA'
pcall(function() require("pi").focus_chat_prompt() end)
vim.cmd("startinsert")
LUA
  sleep 0.3
}

type_text() { focus_prompt; _send_bytes "$*"; sleep 0.4; }

# --- macOS output ----------------------------------------------------------

# _sha256 <file>: hex digest, without the filename column. SHA256_BIN wins when
# set (stubs/tests); otherwise sha256sum, then shasum -a 256 (the macOS default).
_sha256() {
  if [ -n "${SHA256_BIN:-}" ]; then
    $SHA256_BIN "$1" 2>/dev/null | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  else
    echo ""
  fi
}

# _sleep_ms <ms>: sub-second sleep without depending on GNU sleep suffixes.
_sleep_ms() {
  local ms="${1:-80}"
  sleep "$(printf '%d.%03d' $((ms / 1000)) $((ms % 1000)))"
}

# _filesize <file>: bytes, without depending on GNU stat (macOS: stat -f%z).
_filesize() {
  stat -f%z "$1" 2>/dev/null || stat -c%s "$1" 2>/dev/null || echo 0
}

# shot <name>: capture one TRUSTWORTHY frame (A3).
#   1. a CGWindowID must exist, else Screen Recording was denied (G27)
#   2. force a redraw over RPC — the round trip is the synchronization point
#   3. wait one frame (GUI_FRAME_MS; a wait, never a pass condition)
#   4. capture twice
#   5. identical hashes = stable; otherwise retry up to GUI_SHOT_RETRIES
#   6. still unstable => SHOTS_FAIL + WARN (never silently accept a torn frame)
#   7. G27 floor: a real UI at Retina scale is far bigger than 20000B
#   8. only then move .a.png into place and count it
shot() {
  local name="$1" out="$SHOTDIR/$1.png" a="$SHOTDIR/.$1.a.png" b="$SHOTDIR/.$1.b.png"
  local tries=$((GUI_SHOT_RETRIES + 1)) i ha hb sz win
  win=$(_state WIN WIN)

  if [ -z "$win" ]; then
    echo "  [shot SKIP] no CGWindowID — Screen Recording not granted to this terminal (G27)"
    SHOTS_FAIL=$((SHOTS_FAIL + 1))
    rm -f "$a" "$b"
    return 1
  fi

  # Not fatal: the capture below still reports what it sees, and a dead RPC is
  # already counted by whichever q/wait noticed it.
  _rpc "$NVIM_BIN" --server "$SOCK" --remote-expr 'execute("redraw!")' >/dev/null 2>&1 || true
  _sleep_ms "${GUI_FRAME_MS:-80}"

  for ((i = 1; i <= tries; i++)); do
    if ! $SCREENCAPTURE_BIN -x -o -l "$win" "$a" 2>/dev/null \
      || ! $SCREENCAPTURE_BIN -x -o -l "$win" "$b" 2>/dev/null; then
      echo "  [shot FAIL] screencapture errored — grant Screen Recording to this terminal,"
      echo "              restart the terminal, re-run (G27)"
      SHOTS_FAIL=$((SHOTS_FAIL + 1))
      rm -f "$a" "$b"
      return 1
    fi
    ha=$(_sha256 "$a"); hb=$(_sha256 "$b")
    if [ -n "$ha" ] && [ "$ha" = "$hb" ]; then break; fi
    ha=""; hb=""
  done
  if [ -z "$ha" ]; then
    echo "  [shot WARN] frame unstable: $a != $b (after $tries capture(s)) — the window is still drawing (A3)"
    SHOTS_FAIL=$((SHOTS_FAIL + 1))
    rm -f "$a" "$b"
    return 1
  fi

  sz=$(_filesize "$a")
  if [ "$sz" -lt 20000 ]; then
    echo "  [shot WARN] $a is only ${sz}B — looks blank; check Screen Recording (G27)"
    SHOTS_FAIL=$((SHOTS_FAIL + 1))
    rm -f "$a" "$b"
    return 1
  fi

  mv -f "$a" "$out"
  rm -f "$b"
  SHOTS_OK=$((SHOTS_OK + 1))
  echo "  screenshot: $out"
}

# --- OS-independent assertions ----------------------------------------------

# _expected_fail <name>: is this name a declared negative control?
_expected_fail() {
  [ -n "${PI_GUI_EXPECT_FAIL:-}" ] || return 1
  case ",$PI_GUI_EXPECT_FAIL," in *",$1,"*) return 0 ;; esac
  return 1
}

# check <name> <got> <want>: one assertion. Counted (CHECKS) so summary can
# tell "everything passed" from "nothing ran". A name listed in
# PI_GUI_EXPECT_FAIL is a NEGATIVE CONTROL: it must fail, or the assertion is
# decorative (B2).
check() {
  CHECKS=$((CHECKS + 1))
  if _expected_fail "$1"; then
    CONSUMED_EXPECT="$CONSUMED_EXPECT|$1|"
    if [ "$2" = "$3" ]; then
      echo "[FAIL] negative control '$1' PASSED — this assertion cannot fail"
      FAIL=$((FAIL + 1))
    else
      echo "[PASS-NEG] $1 (expected red)"
      PASS=$((PASS + 1))
    fi
    return 0
  fi
  if [ "$2" = "$3" ]; then echo "[PASS] $1"; PASS=$((PASS+1));
  else echo "[FAIL] $1  got='$2' want='$3'"; FAIL=$((FAIL+1)); fi
}

# wait_for '<lua-bool-expr>' [tries]: poll until the expression is true. A
# timeout is a FAILURE (WAITS_FAIL) that also returns 1, so callers can abort.
wait_for() {
  local tries="${2:-40}" i
  for ((i=0;i<tries;i++)); do [ "$(q "$1")" = "true" ] && return 0; sleep 0.25; done
  WAITS_FAIL=$((WAITS_FAIL + 1))
  echo "[FAIL] wait_for '$1' still false after ${tries} tries" >&2
  return 1
}

# must_wait '<expr>' [tries]: the counted, loud form of wait_for. Use it where
# a timeout means "stop here": the run script does `must_wait '...' || exit 1`.
must_wait() {
  local expr="$1" tries="${2:-40}"
  if wait_for "$expr" "$tries"; then return 0; fi
  echo "[ABORT] must_wait: '$expr' never became true (${tries} tries) — refusing to assert on a state that never arrived" >&2
  return 1
}

# assert_text <name> <got> <want>: check, then abort loudly on a mismatch. The
# assertion is written once, here — never retyped at each call site.
assert_text() {
  check "$1" "$2" "$3"
  if [ "$2" != "$3" ]; then
    echo "[ABORT] assert_text '$1': got='$2' want='$3'" >&2
    return 1
  fi
  return 0
}

# normal: leave insert/visual mode so normal-mode/leader mappings fire (G12).
normal() {
  send Escape; local i m
  for ((i=0;i<20;i++)); do
    m=$(q 'vim.api.nvim_get_mode().mode')
    case "$m" in n*|v*) return 0 ;; esac
    send Escape
  done
}

# Convenience readers for the prompt buffer / history store.
prompt_text() { qlua <<'LUA'
local p
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[b].filetype == "pi-chat-prompt" then p = b break end
end
RESULT = p and table.concat(vim.api.nvim_buf_get_lines(p, 0, -1, false), "\n") or ""
LUA
}
prompt_empty() { qlua <<'LUA'
local p
for _, b in ipairs(vim.api.nvim_list_bufs()) do
  if vim.bo[b].filetype == "pi-chat-prompt" then p = b break end
end
RESULT = p and (vim.trim(table.concat(vim.api.nvim_buf_get_lines(p, 0, -1, false), "\n")) == "") and "true" or "false"
LUA
}
last_two_history() { qlua <<'LUA'
local e = require("pi.prompt_history").get():entries(); local n = #e
RESULT = (n >= 2) and (e[n - 1] .. " | " .. e[n]) or ("ONLY:" .. table.concat(e, " | "))
LUA
}

# gui_lib: inject the Lua observer library and verify it loaded intact (P7).
# A missing/older gui_lib.lua is a FAIL, not a crash: `:luafile` fails quietly,
# the version query answers "none", and the check below goes red.
gui_lib() { # inject the Lua observer library and verify it loaded intact
  _rpc "$NVIM_BIN" --server "$SOCK" --remote-expr "execute('luafile $GUI_LIB')" >/dev/null 2>&1 || true
  check "gui_lib loaded (want v$GUI_LIB_VERSION)" "$(q 'GUI and GUI.VERSION or "none"')" "$GUI_LIB_VERSION"
  check "gui_lib API self-consistent" "$(q 'GUI and (GUI.API_COUNT == #GUI.api()) and "true" or "false"')" "true"
}

summary() {
  local rc=0 name logged
  # Fold in RPC deaths recorded by subshells (see RPC_FAIL_LOG above).
  if [ -f "$RPC_FAIL_LOG" ]; then
    logged=$(wc -l < "$RPC_FAIL_LOG" | tr -d ' ')
    [ "${logged:-0}" -gt "$RPC_FAIL" ] && RPC_FAIL=$logged
  fi
  echo "=================================="
  echo "PASS=$PASS FAIL=$FAIL CHECKS=$CHECKS WAITS_FAIL=$WAITS_FAIL RPC_FAIL=$RPC_FAIL SHOTS_OK=$SHOTS_OK SHOTS_FAIL=$SHOTS_FAIL"
  echo "=================================="

  if [ -n "${PI_GUI_EXPECT_FAIL:-}" ]; then
    # Every name must have been consumed by a check: a typo would otherwise
    # prove a negative control that never existed (B2).
    local -a names=()
    IFS=',' read -r -a names <<< "$PI_GUI_EXPECT_FAIL"
    for name in "${names[@]}"; do
      [ -z "$name" ] && continue
      case "$CONSUMED_EXPECT" in
        *"|$name|"*) ;;
        *)
          echo "unconsumed negative control '$name' — no check named '$name' ran (typo in PI_GUI_EXPECT_FAIL?)" >&2
          rc=1
          ;;
      esac
    done
  fi

  if [ "$PASS" -eq 0 ]; then
    if [ "${ALLOW_ZERO_ASSERTIONS:-0}" = "1" ]; then
      echo "WARN: 0 assertions ran — ALLOW_ZERO_ASSERTIONS=1, so this run is judged on pixels only" >&2
      if [ "$SHOTS_OK" -le 0 ]; then
        echo "0 assertions AND 0 screenshots — there is nothing here to call green" >&2
        rc=1
      fi
    else
      echo "0 assertions ran — green means nothing (set ALLOW_ZERO_ASSERTIONS=1 for a pixel-only probe)" >&2
      rc=1
    fi
  fi
  if [ "$FAIL" -gt 0 ]; then
    echo "$FAIL assertion(s) FAILED" >&2
    rc=1
  fi
  if [ "$WAITS_FAIL" -gt 0 ]; then
    echo "$WAITS_FAIL wait(s) timed out" >&2
    rc=1
  fi
  if [ "$RPC_FAIL" -gt 0 ]; then
    echo "$RPC_FAIL RPC call(s) got no answer from $SOCK — the editor is dead or blocked (A1)" >&2
    rc=1
  fi
  if [ "$SHOTS_FAIL" -gt 0 ]; then
    echo "$SHOTS_FAIL screenshot(s) were SKIPped/failed — no pixels captured (G27)" >&2
    rc=1
  fi
  return $rc
}
