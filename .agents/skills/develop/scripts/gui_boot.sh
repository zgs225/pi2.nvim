#!/usr/bin/env bash
# gui_boot.sh — the ONLY boot entry for a pi.nvim GUI verification run (D2).
#
# SOURCE it, do not exec it: the run script needs the harness helpers, the
# counters (`PASS`/`FAIL`/`SHOTS_OK`) and the cleanup trap in ITS OWN shell.
#
#   #!/usr/bin/env bash
#   RUN=${RUN:-/tmp/pi_gui_run}; export RUN
#   HARNESS_DIR=$(cd "$(dirname "$0")" && pwd)
#   source "$HARNESS_DIR/gui_boot.sh" || exit 1   # <- launches nvim, isolates, opens ONE chat
#   ... assertions, `shot`, `summary || exit 1`
#
# It may also be run directly (`bash gui_boot.sh`): the RPC state lives in the
# nvim instance, so booting from a child shell works — only the shell variables
# and the EXIT trap stay in the child, which is why sourcing is the documented
# form.
#
# Preconditions: RUN=<dir> (exported). The whole run keys off it:
#   $RUN.WIN/.display/.pids  written by gui_launch.sh
#   $RUN/agent               PI_CODING_AGENT_DIR for this instance   (isolation)
#   $RUN/pidata              prompt-history base dir, wiped every boot (isolation)
# RUN must be a plain path (no spaces/quotes): it is interpolated into Lua sent
# over RPC, and `nvim --server` already forbids spaces in the socket path.
#
# Postconditions (exit 0 means "assertions may start"):
#   $SOCK answers RPC · pi2.nvim loaded (`:Pi` exists) · exactly one chat open
#   prompt focused and in insert mode · isolation exported AND effective
#   `GUI.health()` printed once · an EXIT trap runs gui_cleanup.sh (unless GUI_KEEP=1)
# Exit codes: 0 = ready; 1 = a step did not happen, and the FAILED step is named
# on ONE line (plus the harness's own [FAIL] line when a check failed).
#
# Every wait below is a BOUNDED poll (`wait_for`, or a counted loop for the
# launch files). A fixed `sleep` is never a success condition — it is only the
# spacing inside a loop that gives up with a reason (G13).

# --- layout -----------------------------------------------------------------
BOOT_SELF=${BASH_SOURCE[0]}
HARNESS_DIR=${HARNESS_DIR:-$(cd "$(dirname "$BOOT_SELF")" && pwd)}
export HARNESS_DIR

# Constants mirrored from gui_lib.lua (P7): the harness compares them with what
# the INSTANCE reports, so a stale copy of the library in /tmp or `$RUN` cannot
# pass silently. Defaults only — a newer gui_harness.sh may define its own.
GUI_LIB=${GUI_LIB:-$HARNESS_DIR/gui_lib.lua}
GUI_LIB_VERSION=${GUI_LIB_VERSION:-1}
GUI_API_COUNT=${GUI_API_COUNT:-52}

# --- helpers (defined before sourcing so a newer harness always wins) -------

# Bounded wait for a file to appear (launch writes $RUN.WIN/.display).
gui_boot_wait_file() {
    local file=$1 tries=${2:-80} i
    for ((i = 0; i < tries; i++)); do
        [ -s "$file" ] && return 0
        sleep 0.25
    done
    return 1
}

# One line naming the failed step — the reader must not have to re-derive it
# from a wall of RPC output.
gui_boot_fail() {
    echo "gui_boot: FAILED step: $1${2:+ — $2}" >&2
}

# Poll rpc_alive (harness helper) without depending on its retry count.
gui_boot_wait_rpc() {
    local tries=${1:-80} i
    for ((i = 0; i < tries; i++)); do
        if rpc_alive 2>/dev/null; then
            return 0
        fi
        sleep 0.25
    done
    return 1
}

# --- the boot itself --------------------------------------------------------
gui_boot() {
    local step="preflight" why=""

    if [ -z "${RUN:-}" ] || [ "$RUN" = "/" ]; then
        gui_boot_fail "$step" "RUN='${RUN:-<empty>}' — point RUN at a run dir (e.g. /tmp/pi_gui_run), never / or empty"
        return 1
    fi
    export RUN
    mkdir -p "$RUN" || {
        gui_boot_fail "$step" "cannot create RUN dir $RUN"
        return 1
    }
    SOCK=${SOCK:-$RUN.sock}
    export SOCK

    # Cleanup is armed as soon as an instance exists, not at the end of boot: a
    # boot that fails after the launch (`:Pi` never registered, RPC dead) must
    # still leave no Xvfb/wezterm/nvim behind. By pid (G16): a `pkill -f`
    # pattern also matches the shell running it.
    if [ "${GUI_KEEP:-0}" != "1" ]; then
        trap 'bash "$HARNESS_DIR/gui_cleanup.sh"' EXIT
    fi

    # --- launch -------------------------------------------------------------
    # The agent dir MUST be exported before nvim starts: the pi child process is
    # spawned by that nvim, so an export after the launch lands in the wrong
    # process tree and the run writes ~/.pi/agent (the pollution this whole
    # harness exists to prevent).
    step="launch"
    export PI_CODING_AGENT_DIR="$RUN/agent"
    mkdir -p "$PI_CODING_AGENT_DIR" || {
        gui_boot_fail "$step" "cannot create $PI_CODING_AGENT_DIR"
        return 1
    }

    if [ -s "$RUN.WIN" ]; then
        echo "gui_boot: reusing the instance in $RUN.WIN (delete it or run gui_cleanup.sh to relaunch)"
    else
        bash "$HARNESS_DIR/gui_launch.sh" "$@" >"$RUN.launch.log" 2>&1 || true
        if ! gui_boot_wait_file "$RUN.WIN" 160; then
            gui_boot_fail "$step" "no $RUN.WIN after gui_launch.sh — wezterm/nvim did not map (see $RUN.launch.log and $RUN.wezterm.log)"
            return 1
        fi
        echo "gui_boot: launched (WIN=$(cat "$RUN.WIN" 2>/dev/null) DISPLAY=$(cat "$RUN.display" 2>/dev/null))"
    fi

    # --- harness ------------------------------------------------------------
    # shellcheck source=gui_harness.sh
    source "$HARNESS_DIR/gui_harness.sh"


    # Contract helpers the D2 work was written against. `declare -F` guards mean
    # a newer gui_harness.sh is used as-is and an older one still boots.
    declare -F rpc_alive >/dev/null || rpc_alive() { [ "$(q '1+1')" = "2" ]; }
    declare -F gui_lib >/dev/null || gui_lib() {
        nvim --server "$SOCK" --remote-expr "execute('luafile $GUI_LIB')" >/dev/null 2>&1 || true
        local v n
        v=$(q "GUI and GUI.VERSION or 'none'")
        check "gui_lib loaded (want v$GUI_LIB_VERSION)" "$v" "$GUI_LIB_VERSION"
        n=$(q 'GUI and #GUI.api() or 0')
        check "gui_lib API surface (want $GUI_API_COUNT)" "$n" "$GUI_API_COUNT"
    }

    step="rpc_alive"
    if ! gui_boot_wait_rpc 80; then
        gui_boot_fail "$step" "no RPC answer on $SOCK — stale $RUN.WIN? run gui_cleanup.sh (log: $RUN.wezterm.log)"
        return 1
    fi
    # Startup polls are EXPECTED to fail while wezterm/nvim come up (the socket
    # does not exist yet); every one of them went through `q` and counted as a
    # dead RPC. Reset the counter and the subshell log now that the editor is
    # demonstrably alive — otherwise a slow launch turns a perfectly good run red
    # with RPC_FAIL=N, and the number would not describe a real failure.
    RPC_FAIL=0
    [ -n "${RPC_FAIL_LOG:-}" ] && : > "$RPC_FAIL_LOG"
    check "boot: rpc alive" "$(q '1+1')" "2"

    # --- gui_lib ------------------------------------------------------------
    step="gui_lib"
    if [ ! -f "$GUI_LIB" ]; then
        gui_boot_fail "$step" "missing $GUI_LIB (the observation layer this boot asserts with)"
        return 1
    fi
    echo "gui_boot: loading $GUI_LIB"
    gui_lib
    if [ "$(q 'GUI and GUI.VERSION or "none"')" != "$GUI_LIB_VERSION" ]; then
        gui_boot_fail "gui_lib" "GUI did not load from $GUI_LIB — no observer layer, so no assertion below is meaningful"
        return 1
    fi

    # --- load the plugin (before any isolation call needs its modules) ------
    step="load pi2.nvim"
    runlua <<'LUA'
local ok, lazy = pcall(require, "lazy")
if ok and type(lazy) == "table" and type(lazy.load) == "function" then
    pcall(lazy.load, { plugins = { "pi2.nvim" } })
end
LUA
    if ! wait_for 'vim.fn.exists(":Pi") == 2' 80; then
        gui_boot_fail "$step" ":Pi still does not exist after lazy-loading pi2.nvim (PI_DEV_DIR wrong, or the plugin errored: :Pi no command)"
        return 1
    fi

    # --- isolation ----------------------------------------------------------
    # pidata is wiped EVERY boot: a leftover history file makes the next round
    # read the previous round's draft, so "prompt starts empty" fails on the
    # second run of an otherwise correct script (the residue that was found in
    # /tmp/pi_gui2/pidata/history last batch).
    step="isolate"
    rm -rf "$RUN/pidata"
    mkdir -p "$RUN/pidata" || {
        gui_boot_fail "$step" "cannot create $RUN/pidata"
        return 1
    }
    runlua <<LUA
vim.env.PI_CODING_AGENT_DIR = "$RUN/agent"
local ok, ph = pcall(require, "pi.prompt_history")
if ok and type(ph) == "table" and type(ph._set_base_dir) == "function" then
    ph._set_base_dir("$RUN/pidata")
end
LUA
    why=$(q 'require("pi.prompt_history").base_dir()')
    if [ "$why" != "$RUN/pidata" ]; then
        gui_boot_fail "$step" "history base_dir is '$why', want '$RUN/pidata' (pi.prompt_history unavailable?)"
        return 1
    fi
    check "boot: pidata history base" "$why" "$RUN/pidata"

    # --- open exactly ONE chat ---------------------------------------------
    # `:Pi` is a TOGGLE: calling it on an instance that already has a chat
    # CLOSES it, and the next assertion then measures a closed window.
    step="open chat"
    if [ "$(q 'GUI.prompt.buf() ~= nil and "yes" or "no"')" != "yes" ]; then
        runlua <<'LUA'
pcall(vim.cmd, "Pi")
LUA
    fi
    if ! wait_for 'GUI.prompt.buf() ~= nil and GUI.prompt.win() ~= nil' 80; then
        gui_boot_fail "$step" "no prompt buffer+window after :Pi (plugin loaded but the chat did not open — see :messages in $RUN)"
        return 1
    fi
    check "boot: one prompt buffer" "$(q 'GUI.prompt.buf() ~= nil and "yes" or "no"')" "yes"

    # --- focus + insert -----------------------------------------------------
    step="focus prompt"
    if [ "$(q 'GUI.prompt.focus() and "true" or "false"')" != "true" ]; then
        gui_boot_fail "$step" "prompt window $(q 'GUI.prompt.win() or -1') is not the current window after pi.focus_chat_prompt()"
        return 1
    fi
    step="insert mode"
    if [ "$(q 'GUI.prompt.insert() and "true" or "false"')" != "true" ]; then
        gui_boot_fail "$step" "still in mode '$(q 'vim.api.nvim_get_mode().mode')' — typed keys would go to normal mode"
        return 1
    fi
    check "boot: insert mode" "$(q 'vim.api.nvim_get_mode().mode')" "i"

    # X input focus is a SEPARATE thing from neovim's current window. The private
    # Xvfb display has no window manager, so no window is ever given X focus and
    # `xdotool type --window` delivers nothing: the prompt stays empty, every
    # assertion about "what was typed" reads an untouched buffer, and the run
    # looks green because nothing happened at all.
    step="x input focus"
    if [ -n "${WIN:-}" ] && command -v xdotool >/dev/null 2>&1; then
        xdotool windowfocus "$WIN" >/dev/null 2>&1 || true
        # `xdotool getwindowfocus` answers in DECIMAL while gui_launch.sh writes
        # hex into $RUN.WIN — compare normalized ids, not their spellings.
        local win_id
        win_id=$(printf '%d' "${WIN:-0}" 2>/dev/null || echo none)
        check "boot: x input focus" "$(xdotool getwindowfocus 2>/dev/null || echo none)" "$win_id"
    else
        echo "gui_boot: SKIP x input focus (no WIN or no xdotool) — typed keys may not arrive"
    fi

    # --- isolation, measured inside the instance ---------------------------
    step="hermetic"
    why=$(q 'GUI.env.hermetic_ok() and "true" or GUI.env.hermetic().why')
    check "boot: agent dir is the run's" "$(q 'GUI.env.agent_dir()')" "$RUN/agent"
    check "boot: hermetic (no real ~/.pi, no real history)" "$why" "true"
    if [ "$why" != "true" ]; then
        gui_boot_fail "$step" "$why"
        return 1
    fi

    # --- the frame in one round trip ---------------------------------------
    echo "--- GUI.health() ---"
    q 'GUI.dump(GUI.health())'
    echo

    # --- teardown -----------------------------------------------------------
    if [ "${GUI_KEEP:-0}" = "1" ]; then
        echo "gui_boot: GUI_KEEP=1 — instance left running (cleanup: RUN=$RUN bash $HARNESS_DIR/gui_cleanup.sh)"
    else
        echo "gui_boot: cleanup armed (EXIT trap → gui_cleanup.sh; set GUI_KEEP=1 to keep the instance)"
    fi

    echo "gui_boot: ready (RUN=$RUN SOCK=$SOCK WIN=$(cat "$RUN.WIN" 2>/dev/null))"
    return 0
}

if [ "$BOOT_SELF" != "$0" ]; then
    # Sourced: a failure must abort the CALLER's script, so propagate with
    # `return` (its exit value becomes the caller's `|| exit 1`).
    gui_boot "$@" || return 1
else
    gui_boot "$@"
    exit $?
fi
