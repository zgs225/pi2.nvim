#!/usr/bin/env bash
# Re-record the pi2.nvim marketing assets on a PRIVATE virtual X display.
#
# It runs a REAL WezTerm + Neovim on Xvfb, drives them with real xdotool
# keypresses, captures the stills selected by PI_DEMO_SHOTS (all nine by
# default: chat, tools, diff-review, model-picker, subsessions, sessions,
# goal, loop-builder, ask) and one screen recording, encodes assets/demo.mp4
# + assets/demo.gif, and tears everything down again.
#
# Nothing is ever shown on the user's :0 and no window/focus on :0 is touched:
# every command in this script runs against the Xvfb display this script starts.
#
# Isolation:
#   * a private Xvfb display (first free :7..:40), never :0
#   * a private WezTerm mux socket ($RUN/mux), never the user's
#   * a private agent dir ($RUN/agent) copied from ~/.pi/agent (config only)
#   * a scratch project ($RUN/proj) with its own git repo
#   * prompt history + draft redirected into $RUN/nvim by RPC
#
# Requirements: Xvfb, wezterm, nvim, xdotool, maim, ImageMagick (identify),
# ffmpeg/ffprobe, pi on PATH, and the CaskaydiaCove Nerd Font.
#
# Usage:  bash scripts/demo/capture.sh
# Env:    PI_DEMO_RUN=/tmp/pi_demo   run directory (default)
#         PI_DEMO_MODEL=...          model for the demo turn (default: engine default)
#         PI_DEMO_SHOTS=chat,tools   comma-separated stills to capture (default: all)
#                                    The setup each selected still needs still
#                                    runs (the demo turn, sub-session, ...);
#                                    with a subset the video is skipped unless
#                                    PI_DEMO_SKIP_VIDEO=0 is set explicitly.
#         PI_DEMO_SKIP_VIDEO=1       skip recording/encoding demo.mp4 and demo.gif
#                                    (implied by a PI_DEMO_SHOTS subset)
#
# Re-running is safe: the script kills a previous instance it can identify
# (WezTerm on its own display, nvim/pi holding its own socket), resets the
# scratch project and the isolated agent sessions, and replaces the assets
# (only the selected stills when PI_DEMO_SHOTS is a subset).
set -euo pipefail

# The chat timestamps use os.date("%b ...") and must read "Dec 1", never "12月":
# force the C locale for every child (nvim, pi, ffmpeg) regardless of the host.
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ASSETS="$ROOT/assets"
RUN="${PI_DEMO_RUN:-/tmp/pi_demo}"
SHOTS="$RUN/shots"
SOCK="$RUN.sock"
OUT="$RUN/rpc.out"
AGENT="$RUN/agent"
PROJ="$RUN/proj"
W=1600
H=1000

XVFB_PID=""
FFMPEG_PID=""
WIN=""
T_REC=""
T_CR=""
T_DIFF=""
DISPLAY_N=""
TAB1=""
USER_WIN_BEFORE=""

mkdir -p "$RUN" "$SHOTS" "$ASSETS"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
die() { log "FATAL: $*"; exit 1; }

# ---------------------------------------------------------------- selection
ALL_SHOTS="chat tools diff-review model-picker subsessions sessions goal loop-builder ask"
if [ -n "${PI_DEMO_SHOTS:-}" ]; then
    SELECTED="$(printf '%s' "$PI_DEMO_SHOTS" | tr ',' ' ')"
else
    SELECTED="$ALL_SHOTS"
fi
for _s in $SELECTED; do
    case " $ALL_SHOTS " in
        *" $_s "*) ;;
        *) die "unknown PI_DEMO_SHOTS entry '$_s' (known: $ALL_SHOTS)" ;;
    esac
done
WANT_SHOTS=" $SELECTED "
want_shot() {
    case "$WANT_SHOTS" in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# Video is on by default. Setting PI_DEMO_SHOTS to a subset implies stills-only;
# PI_DEMO_SKIP_VIDEO=0 overrides that, =1 always disables it.
WANT_VIDEO=1
if [ "${PI_DEMO_SKIP_VIDEO:-0}" = "1" ]; then
    WANT_VIDEO=0
fi
if [ -n "${PI_DEMO_SHOTS:-}" ] && [ "${PI_DEMO_SKIP_VIDEO:-}" != "0" ]; then
    WANT_VIDEO=0
fi
NEED_TURN=0
if [ "$WANT_VIDEO" = 1 ] || want_shot chat || want_shot tools || want_shot diff-review \
    || want_shot model-picker || want_shot subsessions || want_shot sessions; then
    NEED_TURN=1
fi
NEED_HINTS=0
if [ "$WANT_VIDEO" = 1 ] || want_shot diff-review; then
    NEED_HINTS=1
fi
NEED_PICKER=0
if [ "$WANT_VIDEO" = 1 ] || want_shot model-picker; then
    NEED_PICKER=1
fi
NEED_SUB=0
if want_shot subsessions || want_shot sessions; then
    NEED_SUB=1
fi

# ---------------------------------------------------------------- screenshots
# The X server display is chosen before any X client starts.
pick_display() {
    local n
    for n in $(seq 7 40); do
        if [ ! -e "/tmp/.X11-unix/X$n" ]; then
            echo "$n"
            return 0
        fi
    done
    return 1
}

kill_display_wezterm() {
    local p d
    # Only WezTerm GUIs whose environment names THIS display are ours. This is
    # a script file, so the pattern never appears in a shell's own cmdline.
    for p in $(pgrep -x wezterm-gui 2>/dev/null || true); do
        d="$(tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^DISPLAY=//p' || true)"
        if [ -n "$DISPLAY_N" ] && [ "$d" = ":$DISPLAY_N" ]; then
            log "  killing leftover wezterm-gui pid $p on :$DISPLAY_N"
            kill "$p" 2>/dev/null || true
        fi
    done
}

kill_demo_nvim() {
    local p
    for p in $(pgrep -f "$SOCK" 2>/dev/null || true); do
        log "  killing leftover demo process pid $p"
        kill "$p" 2>/dev/null || true
    done
}

cleanup() {
    local rc=$? extra
    set +e
    trap - EXIT INT TERM
    log "cleanup"
    if [ -n "$FFMPEG_PID" ]; then
        kill -INT "$FFMPEG_PID" 2>/dev/null || true
        wait "$FFMPEG_PID" 2>/dev/null || true
    fi
    # Kill only our WezTerm: it owns its display, and its process group owns
    # nvim + the pi backend children.
    kill_display_wezterm
    sleep 1
    kill_display_wezterm
    kill_demo_nvim
    sleep 1
    kill_demo_nvim
    if [ -n "$XVFB_PID" ]; then
        kill "$XVFB_PID" 2>/dev/null || true
        wait "$XVFB_PID" 2>/dev/null || true
    fi
    rm -f "$SOCK"
    if [ -S "$SOCK" ]; then rm -f "$SOCK"; fi
    # Verification (reported, never fatal in cleanup).
    extra="$(pgrep -x Xvfb 2>/dev/null | tr '\n' ' ' || true)"
    log "  pgrep -x Xvfb after cleanup: [${extra}]"
    log "  /tmp/.X11-unix: $(ls /tmp/.X11-unix/ 2>/dev/null | tr '\n' ' ')"
    if [ -n "$DISPLAY_N" ] && [ -e "/tmp/.X11-unix/X$DISPLAY_N" ]; then
        log "  WARNING: X$DISPLAY_N socket still present"
    fi
    log "  demo nvim/pi left: [$(pgrep -f "$SOCK" 2>/dev/null | tr '\n' ' ' || true)]"
    if [ -n "$USER_WIN_BEFORE" ]; then
        log "  :0 active window after : $(DISPLAY=:0 xdotool getactivewindow getwindowname 2>/dev/null || echo '<none>')"
    fi
    log "cleanup done (exit $rc)"
    exit "$rc"
}
trap cleanup EXIT INT TERM

# ------------------------------------------------------------------ RPC helpers
# Lua runs from a file, so shell quoting can never mangle it. The file sets
# RESULT; eval_file appends the write and runs the chunk over the nvim socket.
eval_file() {
    local body=$1 runf="$RUN/eval.run.lua"
    rm -f "$OUT"
    {
        # Wrapping the body in a function keeps a `return` inside it (used by
        # the poll loops to stop early) from skipping the RESULT write below.
        printf 'local function __pi_demo_eval()\n'
        cat "$body"
        printf '\nend\nlocal __ok, __err = pcall(__pi_demo_eval)\n'
        printf 'local __f=io.open("%s","w")\n' "$OUT"
        printf 'if __f then __f:write(__ok and tostring(RESULT) or ("ERROR:" .. tostring(__err))) __f:close() end\n'
    } > "$runf"
    nvim --server "$SOCK" --remote-expr "execute('luafile $runf')" >/dev/null 2>&1 || true
    cat "$OUT" 2>/dev/null || true
}

# q '<lua expression>': evaluate one expression expected to yield a value.
q() {
    printf 'RESULT = %s\n' "$1" > "$RUN/q.lua"
    eval_file "$RUN/q.lua"
}

# runlua: side effects only.
runlua() {
    cat > "$RUN/run.lua"
    eval_file "$RUN/run.lua" >/dev/null
}

# wait_lua <description> <timeout-seconds>: stdin is a Lua chunk setting RESULT
# to a boolean.
wait_lua() {
    local desc=$1 timeout=$2 body="$RUN/wait.lua" start now got
    cat > "$body"
    start=$(date +%s)
    while :; do
        got="$(eval_file "$body" 2>/dev/null || true)"
        if [ "$got" = "true" ]; then
            log "  ok: $desc ($(( $(date +%s) - start ))s)"
            return 0
        fi
        now=$(date +%s)
        if [ $((now - start)) -ge "$timeout" ]; then
            log "  TIMEOUT after ${timeout}s: $desc"
            return 1
        fi
        sleep 0.25
    done
}

wait_notify_cleared() {
    wait_lua "notification cleared" 20 <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "notify" then
        RESULT = false return
    end
end
RESULT = true
LUA
}

has_chat() {
    q '(function() for _,b in ipairs(vim.api.nvim_list_bufs()) do if vim.bo[b].filetype == "pi-chat-prompt" then return true end end return false end)()'
}

focus_prompt() {
    runlua <<'LUA'
local s = require("pi.sessions.manager").get()
local pbuf = s and s.chat and s.chat._prompt and s.chat._prompt:buf()
if not pbuf then return end
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == pbuf then
        vim.api.nvim_set_current_win(w)
        vim.cmd("startinsert")
        return
    end
end
LUA
}

clear_prompt() {
    runlua <<'LUA'
local s = require("pi.sessions.manager").get()
local chat = s and s.chat
local pbuf = chat and chat._prompt and chat._prompt:buf()
if not pbuf then return end
vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "" })
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == pbuf then vim.api.nvim_win_set_cursor(w, { 1, 0 }) end
end
LUA
}

# The NvChad statusline renders lua_ls's "$/progress" text from
# nvchad.stl.utils.state.lsp_msg. Never stop or clear the server: poll the real
# rendered value until the workspace has finished loading, and log what was
# polled. LSP_VERIFIED lets later shots take the short path once the boot load
# has been observed to finish.
LSP_VERIFIED=0
lsp_msg() {
    q '(function() local ok,u = pcall(require, "nvchad.stl.utils") if not ok or not u or not u.state then return "" end return tostring(u.state.lsp_msg or "") end)()'
}

wait_lsp_idle() {
    local i msg clients empty=0 seen=0 grace
    if [ "$LSP_VERIFIED" = 1 ]; then grace=2; else grace=40; fi
    for i in $(seq 1 480); do
        msg="$(lsp_msg)"
        clients="$(q '#vim.lsp.get_clients()')"
        if [ -n "$msg" ]; then
            seen=1
            empty=0
        else
            empty=$((empty + 1))
        fi
        if [ "$seen" = 1 ] && [ "$empty" -ge 4 ]; then
            LSP_VERIFIED=1
            log "  lsp idle: state=[] clients=$clients (poll $i, progress seen and finished)"
            return 0
        fi
        if [ "$seen" = 0 ] && [ "$i" -ge "$grace" ]; then
            LSP_VERIFIED=1
            log "  lsp idle: state=[] clients=$clients (poll $i, no progress within grace)"
            return 0
        fi
        if [ $((i % 20)) -eq 0 ]; then
            log "  lsp poll $i: clients=$clients seen=$seen state=[$(printf '%s' "$msg" | cut -c1-60)]"
        fi
        sleep 0.5
    done
    log "  lsp TIMEOUT: state=[$(printf '%s' "$msg" | cut -c1-80)] clients=$(q '#vim.lsp.get_clients()')"
    return 1
}

# ---------------------------------------------------------------- X helpers
send() { xdotool key --window "$WIN" --delay 40 "$@"; sleep 0.35; }
type_text() { xdotool type --window "$WIN" --delay 15 -- "$1"; sleep 0.3; }

normal() {
    local i m
    send Escape
    for i in $(seq 1 20); do
        m="$(q 'vim.api.nvim_get_mode().mode')"
        case "$m" in n* | v*) return 0 ;; esac
        send Escape
    done
    return 0
}

shot() {
    local name=$1 file="$ASSETS/$1.png" wh stddev
    if ! wait_lsp_idle; then
        die "LSP still loading before $name.png; refusing to capture"
    fi
    maim -u -i "$(printf '0x%x' "$WIN")" "$file"
    wh="$(identify -format '%w %h' "$file")"
    stddev="$(identify -format '%[fx:standard_deviation]' "$file")"
    log "  shot $name.png  ${wh}px  stddev=$stddev  $(stat -c%s "$file")B"
    set -- $wh
    [ "$1" -ge 1000 ] || die "$name.png width $1 < 1000"
    [ "$2" -ge 600 ] || die "$name.png height $2 < 600"
    awk -v s="$stddev" 'BEGIN { exit !(s > 0.02) }' || die "$name.png looks blank (stddev=$stddev)"
}

# ---------------------------------------------------------------- preflight
for tool in Xvfb wezterm nvim xdotool maim identify ffmpeg ffprobe pi python3; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done
for f in settings.json models.json; do
    [ -f "$HOME/.pi/agent/$f" ] || die "missing $HOME/.pi/agent/$f"
done
[ -f "$ROOT/contrib/permission/index.ts" ] || die "missing contrib permission extension"

USER_WIN_BEFORE="$(DISPLAY=:0 xdotool getactivewindow getwindowname 2>/dev/null || echo '<none>')"
log ":0 active window before: $USER_WIN_BEFORE"

DISPLAY_N="$(pick_display)" || die "no free X display in :7..:40"
export DISPLAY=":$DISPLAY_N"
log "private display $DISPLAY"

# Stop a previous run of THIS harness, then wipe its state.
kill_demo_nvim
kill_display_wezterm
rm -rf "$RUN/agent/sessions" "$RUN/agent/extensions" "$RUN/nvim" "$RUN/draft.txt"
mkdir -p "$RUN/agent/sessions" "$RUN/agent/extensions" "$RUN/nvim"

log "copying engine config into $AGENT"
for f in settings.json models.json auth.json cliproxyapi.json cliproxyapi-models.json models-store.json; do
    if [ -f "$HOME/.pi/agent/$f" ]; then cp -p "$HOME/.pi/agent/$f" "$AGENT/$f"; fi
done
ln -sfn "$HOME/.pi/agent/npm" "$AGENT/npm"
ln -sfn "$HOME/.pi/agent/themes" "$AGENT/themes"
cp "$ROOT/contrib/permission/index.ts" "$AGENT/extensions/diff-permission.ts"
# The demo permission extension intercepts edit/write for the diff-review shot.
# The bundled goal extension tells the model to maintain its own metadata plan
# file in the pi session directory (<session-id>.<goal-id>.goal.md); let that
# one harness file through without a review so a real goal turn settles cleanly
# without a plan-file diff tab on top of it (a real permission policy would
# exempt its agent's metadata the same way).
python3 - "$AGENT/extensions/diff-permission.ts" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
needle = "if (!path) return undefined\n"
replacement = (
    needle
    + "\n        // Demo: the goal harness plan file is metadata, not a user edit.\n"
    + "        if (/(^|\\/)\\.pi\\/goal\\.md$/.test(path) || /\\.goal\\.md$/.test(path)) return undefined\n"
)
if needle not in s:
    sys.exit("diff-permission.ts: insertion point not found (update scripts/demo/capture.sh)")
open(p, "w").write(s.replace(needle, replacement, 1))
PY

log "resetting scratch project"
rm -rf "$PROJ"
mkdir -p "$PROJ"
cat > "$PROJ/greet.lua" <<'LUA'
local M = {}

function M.greet(name)
    return "Hello, " .. name .. "!"
end

return M
LUA
(
    cd "$PROJ"
    git init -q -b main
    git add -A
    git -c user.email=demo@example.com -c user.name=Demo commit -qm "init demo project"
)

# ---------------------------------------------------------------- Xvfb + GUI
log "starting Xvfb :$DISPLAY_N (${W}x${H})"
Xvfb ":$DISPLAY_N" -screen 0 "${W}x${H}x24" -nolisten tcp -noreset >"$RUN/xvfb.log" 2>&1 &
XVFB_PID=$!
for i in $(seq 1 40); do [ -S "/tmp/.X11-unix/X$DISPLAY_N" ] && break; sleep 0.1; done
[ -S "/tmp/.X11-unix/X$DISPLAY_N" ] || die "Xvfb did not create /tmp/.X11-unix/X$DISPLAY_N"
sleep 0.5

export WEZTERM_UNIX_SOCKET="$RUN/mux"
log "launching WezTerm + nvim (PI_DEV_DIR=$ROOT)"
(
    cd "$PROJ"
    PI_DEV_DIR="$ROOT" PI_CODING_AGENT_DIR="$AGENT" \
        wezterm --config-file "$ROOT/scripts/demo/wezterm.lua" start --always-new-process \
        --cwd "$PROJ" -- nvim --listen "$SOCK" "$PROJ/greet.lua" >"$RUN/wezterm.log" 2>&1 &
)
for i in $(seq 1 80); do [ -S "$SOCK" ] && break; sleep 0.25; done
[ -S "$SOCK" ] || die "nvim RPC socket never appeared (see $RUN/wezterm.log)"

for i in $(seq 1 80); do
    WIN="$(xdotool search --onlyvisible --class org.wezfurlong.wezterm 2>/dev/null | tail -1 || true)"
    [ -n "$WIN" ] && break
    sleep 0.25
done
[ -n "$WIN" ] || die "no WezTerm window on $DISPLAY"
log "window id $WIN"
xdotool windowmove "$WIN" 0 0
xdotool windowsize "$WIN" "$W" "$H"
xdotool windowfocus "$WIN"
for i in $(seq 1 40); do nvim --server "$SOCK" --remote-expr '1' >/dev/null 2>&1 && break; sleep 0.25; done
sleep 1.5
# No NvChad tabline anywhere: it would show the pi chat scratch buffer and, for
# the diff review, a "No Name" scratch tab plus the TABS 1 2 page indicator.
runlua <<'LUA'
vim.o.showtabline = 0
LUA
# Load the plugin BEFORE the first key so the demo can run on the SHIPPED
# defaults instead of the author's lazy `opts` (title clamp 20, Chinese verbs,
# 0.6 chat column, custom title model, ...). The user's lazy config runs first
# when the plugin loads; setup({}) then resets Config.options to the shipped
# defaults. The chat itself is opened later by <leader>ap.
runlua <<'LUA'
local ok, lazy = pcall(require, "lazy")
if ok then pcall(function() lazy.load({ plugins = { "pi2.nvim" } }) end) end
local ok_pi, pi = pcall(require, "pi")
if ok_pi then
    pi.setup({})
    -- The shipped values this demo specifically relies on (both are already
    -- the defaults after setup({}); set them explicitly so the intent is
    -- visible and a stale runtime file cannot keep the author's clamp).
    require("pi.config").options.title.max_chars = 40
    require("pi.title").publish(require("pi.config").options.title)
    _G.__pi_demo_shipped = true
else
    _G.__pi_demo_shipped = false
end
LUA
if [ "$(q 'tostring(_G.__pi_demo_shipped == true)')" != "true" ]; then
    log "  WARNING: shipped-default reset failed; the author's lazy opts remain"
else
    log "  shipped defaults active (title.max_chars=40, verbs.use_defaults=true)"
fi
# Only capture after NvChad's rendered LSP progress text has cleared.
wait_lsp_idle || die "NvChad LSP still loading; refusing to start the recording"
# Replace the file view with an untouched scratch buffer. <leader>ap then
# performs pi's full-tab takeover (layout.side.full_tab = "auto"), so the chat,
# :PiSessions and the todo/tasks column fill the tab instead of leaving a
# squeezed file strip. `hidden` keeps greet.lua loaded and lua_ls warm.
runlua <<'LUA'
vim.o.hidden = true
vim.cmd("enew")
vim.o.showtabline = 0
LUA
sleep 0.3

# ---------------------------------------------------------------- recording
if [ "$WANT_VIDEO" = 1 ]; then
    log "starting x11grab recording (${W}x${H} @15fps)"
    T_REC=$(date +%s.%N)
    ffmpeg -y -loglevel error -f x11grab -draw_mouse 0 -video_size "${W}x${H}" -framerate 15 \
        -i "${DISPLAY}.0+0,0" -t 240 -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p \
        "$RUN/demo-raw.mp4" >"$RUN/ffmpeg.log" 2>&1 &
    FFMPEG_PID=$!
    sleep 0.6
else
    log "video recording skipped (PI_DEMO_SKIP_VIDEO / still-only shot selection)"
fi

# ---------------------------------------------------------------- open the chat
log "pressing <leader>ap (real key)"
send comma a p
for i in $(seq 1 24); do [ "$(has_chat)" = "true" ] && break; sleep 0.25; done
if [ "$(has_chat)" != "true" ]; then
    log "  lazy loaded on the first press; pressing <leader>ap again"
    normal
    send comma a p
    for i in $(seq 1 40); do [ "$(has_chat)" = "true" ] && break; sleep 0.25; done
fi
[ "$(has_chat)" = "true" ] || die "the pi chat did not open"

# Isolate user data BEFORE the first send. The shipped defaults were applied
# before the recording; re-assert the two options the review called out and use
# a 0.5 viewer width so the background-tasks panel stays visible next to it.
runlua <<'LUA'
require("pi.prompt_history")._set_base_dir("/tmp/pi_demo/nvim")
require("pi.draft")._set_path("/tmp/pi_demo/draft.txt")
local Config = require("pi.config")
if not _G.__pi_demo_shipped then
    -- Forced load failed: derive the shipped verb list from a defaults-only
    -- setup, restore this session's options, and apply only these two.
    local snapshot = vim.deepcopy(Config.options)
    Config.setup({})
    local shipped_verbs = vim.deepcopy(Config.options.verbs)
    Config.setup(snapshot)
    Config.options.verbs = shipped_verbs
end
Config.options.title.max_chars = 40
require("pi.title").publish(Config.options.title)
Config.options.subagent.viewer.width = 0.5
LUA
clear_prompt
TAB1="$(q 'vim.api.nvim_get_current_tabpage()')"
log "chat open in tab $TAB1"

if wait_lua "pi backend ready (startup block rendered)" 40 <<'LUA'
;(function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[b].filetype == "pi-chat-history" then
            for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
                if l:find("Ask me anything", 1, true) then RESULT = true return end
            end
        end
    end
    RESULT = false
end)()
LUA
then :; else die "pi backend never rendered the startup block"; fi

# ---------------------------------------------------------------- the demo turn
if [ "$NEED_TURN" = 1 ]; then
REQUEST="Add a short docstring comment above the greet function in greet.lua, using the edit tool. Think step by step before editing, then reply in one short sentence without pasting the file."
log "typing the request"
focus_prompt
clear_prompt
type_text "$REQUEST"
send Return
T_CR=$(date +%s.%N)
TURN_START=$(date +%s)

log "waiting for the pre-execution diff review"
wait_lua "diff review tab opens" 180 <<'LUA'
RESULT = #vim.api.nvim_list_tabpages() > 1
LUA
T_DIFF=$(date +%s.%N)
# The default diff keymap hint mode is "dialog". Focus the PROPOSED pane
# explicitly (the review tab's window focus can still be settling right after
# it opens), then open the dialog with `?`, retrying if the key was lost.
runlua <<'LUA'
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local wb = vim.wo[w].winbar or ""
    if wb:find("PROPOSED", 1, true) then
        vim.api.nvim_set_current_win(w)
        return
    end
end
LUA
sleep 0.3
if [ "$NEED_HINTS" = 1 ]; then
diff_hints_open() {
    [ "$(q '(function() for _,w in ipairs(vim.api.nvim_list_wins()) do local c=vim.api.nvim_win_get_config(w) if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-dialog" then return true end end return false end)()')" = "true" ]
}
for attempt in 1 2 3 4; do
    diff_hints_open && break
    send shift+slash
    for i in $(seq 1 10); do diff_hints_open && break; sleep 0.15; done
done
diff_hints_open || die "the diff keymap dialog did not open"
diff_hints_ready() {
    [ "$(q '(function() for _,w in ipairs(vim.api.nvim_list_wins()) do local c=vim.api.nvim_win_get_config(w) local b=vim.api.nvim_win_get_buf(w) if c.relative ~= "" and vim.bo[b].filetype == "pi-dialog" then local t=table.concat(vim.api.nvim_buf_get_lines(b,0,-1,false),"\n") if t:find("Accept",1,true) and t:find("Reject",1,true) then return true end end end return false end)()')" = "true" ]
}
diff_hints_ready || die "the diff keymap dialog does not list Accept/Reject"
if want_shot diff-review; then
    # Cursor on the last line, at its end, so the block cursor covers no label.
    send G
    sleep 0.2
    send dollar
    sleep 0.3
    diff_hints_open || die "the diff keymap dialog closed before the screenshot"
    diff_hints_ready || die "the diff keymap hints disappeared before the screenshot"
    log "  diff hints: default dialog open with Accept (<Leader>da) / Reject (<Leader>dr)"
    shot diff-review
fi
log "closing the keymap dialog and accepting with <leader>da"
send Escape
sleep 0.5
else
log "accepting with <leader>da"
fi
send comma d a
wait_lua "review tab closed" 30 <<'LUA'
RESULT = #vim.api.nvim_list_tabpages() == 1
LUA
# The permission extension answers a reviewed edit by blocking the tool with
# an "accepted" reason and flips the persisted message back to non-error in
# message_end; the live event stream already rendered that call as failed.
# Reattach the view right away (the same get_messages replay used on view
# switches; a live rebuild revives the in-flight run) so the chat shows the
# accepted edit as successful for the rest of the turn.
sleep 0.6
log "rebuilding the chat view from the accepted transcript"
runlua <<'LUA'
local Sessions = require("pi.sessions.manager")
local s = Sessions.get()
_G.__pi_demo_reattached = false
if s then
    Sessions.reattach_view(s, function(ok)
        _G.__pi_demo_reattached = ok == true
    end, { focus = false })
else
    _G.__pi_demo_reattached = true
end
LUA
wait_lua "chat view rebuilt from the transcript" 30 <<'LUA'
RESULT = _G.__pi_demo_reattached == true
LUA
wait_lua "the turn settles" 180 <<'LUA'
local s = require("pi.sessions.manager").get()
RESULT = (s ~= nil and s._busy_started_at == nil and s.chat and s.chat._history._status_text == nil)
LUA
sleep 1.2
log "turn finished in $(( $(date +%s) - TURN_START ))s"

if [ "$NEED_PICKER" = 1 ]; then
log "opening the model picker with <leader>am"
normal
send comma a m
if ! wait_lua "model picker opens" 6 <<'LUA'
RESULT = vim.bo[0].filetype == "TelescopePrompt"
LUA
then
    log "  picker did not open; clearing the prompt and retrying"
    runlua <<'LUA'
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-chat-prompt" then vim.api.nvim_buf_set_lines(b, 0, -1, false, { "" }) end
end
LUA
    normal
    send comma a m
    wait_lua "model picker opens (retry)" 20 <<'LUA'
RESULT = vim.bo[0].filetype == "TelescopePrompt"
LUA
fi
sleep 1.0
if want_shot model-picker; then shot model-picker; fi
log "closing the model picker with <Esc>"
for i in 1 2 3 4; do
    [ "$(q 'vim.bo[0].filetype')" != "TelescopePrompt" ] && break
    send Escape
    sleep 0.4
done
if [ "$(q 'vim.bo[0].filetype')" = "TelescopePrompt" ]; then
    die "the model picker did not close with <Esc>"
fi
sleep 0.6
fi # NEED_PICKER
fi # NEED_TURN

# ---------------------------------------------------------------- video encode
if [ "$WANT_VIDEO" = 1 ]; then
log "stopping the recording"
kill -INT "$FFMPEG_PID" 2>/dev/null || true
wait "$FFMPEG_PID" 2>/dev/null || true
FFMPEG_PID=""
[ -s "$RUN/demo-raw.mp4" ] || die "recording is empty"
DUR="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$RUN/demo-raw.mp4")"
log "recorded ${DUR}s"

log "encoding assets/demo.mp4"
# The model turn is the one long, unavoidable idle stretch (it has been 5 s
# and it has been 34 s). Compress ONLY the [<CR>, diff-review] segment 4x and
# keep typing / diff review / model picker at (near) real time. A small global
# speed-up closes the remaining gap to the 30 s budget.
CR_OFF=0; DIFF_OFF=0; WAIT=0; AFTER=0; W=1; SPEED=1.0
if [ -n "$T_CR" ] && [ -n "$T_DIFF" ]; then
    CR_OFF=$(awk -v a="$T_CR" -v b="$T_REC" 'BEGIN { printf "%.2f", a - b }')
    DIFF_OFF=$(awk -v a="$T_DIFF" -v b="$T_REC" 'BEGIN { printf "%.2f", a - b }')
    WAIT=$(awk -v a="$DIFF_OFF" -v b="$CR_OFF" 'BEGIN { printf "%.2f", a - b }')
    AFTER=$(awk -v a="$DUR" -v b="$DIFF_OFF" 'BEGIN { printf "%.2f", a - b }')
    if awk -v w="$WAIT" 'BEGIN { exit !(w > 8) }'; then W=4; fi
fi
if [ "$W" != "1" ]; then
    TOTAL=$(awk -v c="$CR_OFF" -v w="$WAIT" -v d="$W" -v a="$AFTER" 'BEGIN { printf "%.2f", c + w / d + a }')
    if awk -v t="$TOTAL" 'BEGIN { exit !(t > 30) }'; then
        SPEED=$(awk -v t="$TOTAL" 'BEGIN { printf "%.4f", t / 29.0 }')
    fi
    log "  model wait ${WAIT}s -> 4x; offsets CR=${CR_OFF}s diff=${DIFF_OFF}s; overall ${SPEED}x"
    ffmpeg -y -loglevel error -i "$RUN/demo-raw.mp4" \
        -filter_complex "[0:v]trim=start=0:end=${CR_OFF},setpts=PTS-STARTPTS[v0];[0:v]trim=start=${CR_OFF}:end=${DIFF_OFF},setpts=(PTS-STARTPTS)/${W}[v1];[0:v]trim=start=${DIFF_OFF},setpts=PTS-STARTPTS[v2];[v0][v1][v2]concat=n=3:v=1:a=0,setpts=PTS/${SPEED}[out]" \
        -map "[out]" -r 15 -t 30 \
        -c:v libx264 -preset slower -crf 23 -pix_fmt yuv420p -movflags +faststart -an \
        "$ASSETS/demo.mp4"
else
    if awk -v d="$DUR" 'BEGIN { exit !(d > 30) }'; then
        SPEED=$(awk -v d="$DUR" 'BEGIN { printf "%.4f", d / 29.0 }')
        log "  raw ${DUR}s > 30s: speeding up by ${SPEED}x"
        ffmpeg -y -loglevel error -i "$RUN/demo-raw.mp4" \
            -filter:v "setpts=PTS/${SPEED}" -r 15 -t 30 \
            -c:v libx264 -preset slower -crf 23 -pix_fmt yuv420p -movflags +faststart -an \
            "$ASSETS/demo.mp4"
    else
        ffmpeg -y -loglevel error -i "$RUN/demo-raw.mp4" -t 30 \
            -c:v libx264 -preset slower -crf 23 -pix_fmt yuv420p -movflags +faststart -an \
            "$ASSETS/demo.mp4"
    fi
fi
MP4_SIZE=$(stat -c%s "$ASSETS/demo.mp4")
log "  demo.mp4: $(ffprobe -v error -show_entries format=duration -of csv=p=0 "$ASSETS/demo.mp4")s ${MP4_SIZE}B"

log "encoding assets/demo.gif"
ffmpeg -y -loglevel error -i "$ASSETS/demo.mp4" \
    -vf "fps=12,scale=1100:-1:flags=lanczos,split[s0][s1];[s0]palettegen=stats_mode=diff[p];[s1][p]paletteuse=dither=bayer" \
    "$ASSETS/demo.gif"
GIF_SIZE=$(stat -c%s "$ASSETS/demo.gif")
if [ "$GIF_SIZE" -gt 10485760 ]; then
    log "  gif ${GIF_SIZE}B > 10 MB, retrying at fps=8 scale=900"
    ffmpeg -y -loglevel error -i "$ASSETS/demo.mp4" \
        -vf "fps=8,scale=900:-1:flags=lanczos,split[s0][s1];[s0]palettegen=stats_mode=diff[p];[s1][p]paletteuse=dither=bayer" \
        "$ASSETS/demo.gif"
    GIF_SIZE=$(stat -c%s "$ASSETS/demo.gif")
fi
log "  demo.gif: ${GIF_SIZE}B"
else
log "video encoding skipped (no PI_DEMO video requested)"
fi # WANT_VIDEO

if want_shot chat; then
# The shipped config hides an empty todo panel (todo.panel.hide_when_empty =
# true). Open it explicitly with :PiTodo: a manually opened panel keeps its
# empty state, so the three-column screenshot still shows todo above tasks.
runlua <<'LUA'
local found = false
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-todo" then found = true end
end
if not found then vim.cmd("PiTodo") end
LUA
sleep 0.6
runlua <<'LUA'
local h, win
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-chat-history" then h = b end
end
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == h then win = w end
end
if not h or not win then return end
local lines = vim.api.nvim_buf_get_lines(h, 0, -1, false)
for i, l in ipairs(lines) do
    if l:find("Add a short docstring comment above", 1, true) then
        vim.api.nvim_win_set_cursor(win, { i, 0 })
        vim.api.nvim_win_call(win, function() vim.cmd("normal! zt") end)
        break
    end
end
LUA
sleep 0.5
shot chat
fi

if want_shot tools; then
# Default assistant_render = "grouped": the turn's thinking + tool calls are
# folded into one summary row (`▸ N steps · …`). Expand the run, then expand
# its thinking block so the shot shows the full thought and the edit diff.
log "expanding the grouped run and its thinking block"
runlua <<'LUA'
local h, win
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-chat-history" then h = b end
end
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == h then win = w end
end
if not h or not win then return end
local lines = vim.api.nvim_buf_get_lines(h, 0, -1, false)
local target
for i, l in ipairs(lines) do
    if (l:find("▸", 1, true) or l:find("▾", 1, true)) and l:find(" step", 1, true) then
        target = i
        break
    end
end
if target then
    vim.api.nvim_win_set_cursor(win, { target, 0 })
    require("pi.sessions.manager").get().chat._history:toggle_run_block()
end
LUA
sleep 0.5
runlua <<'LUA'
local h, win
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-chat-history" then h = b end
end
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == h then win = w end
end
if not h or not win then return end
local chat = require("pi.sessions.manager").get().chat
local lines = vim.api.nvim_buf_get_lines(h, 0, -1, false)
for i, l in ipairs(lines) do
    if l:find("Thought", 1, true) or l:find("Thinking", 1, true) then
        vim.api.nvim_win_set_cursor(win, { i, 0 })
        chat._history:toggle_thinking_block()
        break
    end
end
LUA
sleep 0.4
runlua <<'LUA'
local h, win
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-chat-history" then h = b end
end
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(w) == h then win = w end
end
if h and win then
    vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(h), 0 })
    vim.api.nvim_win_call(win, function() vim.cmd("normal! zb") end)
end
LUA
sleep 0.5
shot tools
fi

if [ "$NEED_SUB" = 1 ]; then
# ---------------------------------------------------------------- background task
log "starting a real background task (!& sleep 300) for the tasks panel"
# Call the same handler the prompt's `!&` path calls. The prompt itself can be
# left in an awkward state by the model picker / tab switches, and the RPC text
# path is the exact code the prompt runs, so this is the UI's own action.
runlua <<'LUA'
local s = require("pi.sessions.manager").get()
if s and s.chat then s.chat:_send_bash("!& sleep 300", "& sleep 300", false) end
LUA
if ! wait_lua "background task row appears" 30 <<'LUA'
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-tasks" then
        for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
            if l:find("sleep 300", 1, true) then RESULT = true return end
        end
    end
end
RESULT = false
LUA
then
    runlua <<'LUA'
local out = {}
local s = require("pi.sessions.manager").get()
out[#out+1] = "tab=" .. tostring(vim.api.nvim_get_current_tabpage())
out[#out+1] = "mode=" .. vim.api.nvim_get_mode().mode .. " curft=" .. vim.bo[0].filetype
out[#out+1] = "session=" .. tostring(s and s.id) .. " bash_running=" .. tostring(s and s.chat and s.chat._bash_running) .. " streaming=" .. tostring(s and s.chat and s.chat._streaming)
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local ft = vim.bo[b].filetype
    if ft == "pi-chat-prompt" then out[#out+1] = "prompt=[" .. table.concat(vim.api.nvim_buf_get_lines(b,0,-1,false),"|") .. "]" end
    if ft == "pi-tasks" then out[#out+1] = "tasks=[" .. table.concat(vim.api.nvim_buf_get_lines(b,0,-1,false)," | ") .. "]" end
    if ft == "pi-chat-history" then
        local n = vim.api.nvim_buf_line_count(b)
        out[#out+1] = "history_tail=[" .. table.concat(vim.api.nvim_buf_get_lines(b, math.max(0, n-8), -1, false), " / ") .. "]"
    end
end
local f = io.open("/tmp/pi_demo/bg-debug.txt", "w"); f:write(table.concat(out, "\n")); f:close()
LUA
    log "  bg debug: $(tr '
' ' ' < /tmp/pi_demo/bg-debug.txt)"
    maim -u -i "$(printf '0x%x' "$WIN")" "$SHOTS/bg-debug.png"
    die "background task did not start"
fi

# ---------------------------------------------------------------- sub-session
log "spawning a real sub-session (:PiSubNew)"
runlua <<'LUA'
vim.cmd("PiSubNew")
LUA
wait_lua "sub-session task dialog opens" 20 <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-dialog" then
        RESULT = true return
    end
end
RESULT = false
LUA
type_text 'Read greet.lua and explain the module in a 300-word structured answer. Do not edit any files.'
sleep 0.4
send Return
wait_lua "sub-session name dialog opens" 20 <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-dialog" then
        RESULT = true return
    end
end
RESULT = false
LUA
# Give the child a clean 3-word name instead of accepting the truncated task
# default; it is what :PiSessions rows and the viewer title show.
runlua <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    local b = vim.api.nvim_win_get_buf(w)
    if c.relative ~= "" and vim.bo[b].filetype == "pi-dialog" then
        vim.api.nvim_buf_set_lines(b, 0, -1, false, { "Explain greet module" })
        vim.api.nvim_win_set_cursor(w, { 1, #"Explain greet module" })
    end
end
LUA
sleep 0.4
send Return
sleep 2.0
# Keep the parent idle after the child's report settles: suppress just the
# completion-report prompt injection for this child so the demo shows the
# completed child row in :PiSessions and stays ready for the later stills
# (the report delivery itself is covered by the test suite).
runlua <<'LUA'
local Sessions = require("pi.sessions.manager")
local parent = Sessions.get()
if parent and parent.rpc and not _G.__pi_demo_report_hooked then
    local orig_send = parent.rpc.send
    parent.rpc.send = function(self, cmd, cb, ...)
        if
            type(cmd) == "table"
            and cmd.type == "prompt"
            and type(cmd.message) == "string"
            and cmd.message:find('[Sub-session "Explain greet module" completed', 1, true)
        then
            if cb then cb({ success = false, error = "completion report suppressed for demo" }) end
            return true
        end
        return orig_send(self, cmd, cb, ...)
    end
    _G.__pi_demo_report_hooked = true
end
LUA
wait_lua "sub-session appears in :PiSessions" 25 <<'LUA'
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-sessions" then
        for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
            if l:find("▾", 1, true) or l:find("▸", 1, true) then RESULT = true return end
        end
    end
end
RESULT = false
LUA

if want_shot subsessions; then
log "opening the read-only sub-session viewer (:PiSubView)"
runlua <<'LUA'
vim.cmd("PiSubView")
LUA
sleep 1.2
send Return
wait_lua "sub-session viewer float opens" 30 <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-chat-history" then
        RESULT = true return
    end
end
RESULT = false
LUA
wait_lua "viewer streams the child" 60 <<'LUA'
local b
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-chat-history" then
        b = vim.api.nvim_win_get_buf(w)
    end
end
RESULT = false
if not b then return end
local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
local n, parts = 0, {}
for _, l in ipairs(lines) do
    if l ~= "" then n = n + 1 end
    parts[#parts + 1] = l
end
local text = table.concat(parts, "\n")
if text ~= _G.__pi_demo_viewer_last then
    _G.__pi_demo_viewer_last = text
    _G.__pi_demo_viewer_since = vim.uv.now()
end
local stable = _G.__pi_demo_viewer_since and (vim.uv.now() - _G.__pi_demo_viewer_since >= 2500)
RESULT = stable and n >= 8 and text:find("M.greet", 1, true) ~= nil
LUA
# Let the "Sub-session started" notification float time out; it would otherwise
# cover the viewer's lower-left corner.
wait_notify_cleared
sleep 0.5
shot subsessions

log "closing the sub-session viewer"
send Escape
sleep 0.8
fi # want_shot subsessions

if want_shot sessions; then
# ---------------------------------------------------------------- sessions list
log "opening a second session in a new tab (:PiNewTab)"
runlua <<'LUA'
vim.cmd("PiNewTab")
LUA
wait_lua "second tab exists" 30 <<'LUA'
RESULT = #vim.api.nvim_list_tabpages() >= 2
LUA
wait_lua "second tab has a session" 30 <<'LUA'
local s = require("pi.sessions.manager").get()
RESULT = (s ~= nil and s.chat ~= nil)
LUA
sleep 1.0
# Give the second tab a real, explicit name so its :PiSessions row is legible
# immediately (its async title generator has nothing to title yet).
runlua <<'LUA'
vim.cmd("PiSessionName Reply check")
LUA
# The sessions list fetches names asynchronously; wait for the row to update
# instead of photographing its "…" placeholder.
wait_lua "second session row named" 20 <<'LUA'
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].filetype == "pi-sessions" then
        for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
            if l:find("Reply check", 1, true) then RESULT = true return end
        end
    end
end
RESULT = false
LUA
sleep 0.5

log "returning to the first tab (:tabprevious)"
runlua <<'LUA'
vim.cmd("tabprevious")
LUA
for i in $(seq 1 40); do
    [ "$(q 'vim.api.nvim_get_current_tabpage()')" = "$TAB1" ] && break
    sleep 0.25
done
if [ "$(q 'vim.api.nvim_get_current_tabpage()')" != "$TAB1" ]; then
    log "  :tabprevious did not land on tab $TAB1, using :tabnext"
    runlua <<'LUA'
vim.cmd("tabnext")
LUA
    sleep 0.6
fi
log "opening :PiSessions as its own float view"
runlua <<'LUA'
local Sessions = require("pi.ui.sessions")
local tab = vim.api.nvim_get_current_tabpage()
if Sessions.win(tab) then Sessions.close() end
require("pi.config").options.sessions_list.mode = "float"
Sessions.open()
LUA
wait_lua "sessions float opens" 30 <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-sessions" then
        RESULT = true return
    end
end
RESULT = false
LUA
wait_lua "sessions float shows the tree" 30 <<'LUA'
local rows, fold, child = 0, false, false
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    local b = vim.api.nvim_win_get_buf(w)
    if c.relative ~= "" and vim.bo[b].filetype == "pi-sessions" then
        for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
            if l ~= "" then rows = rows + 1 end
            if l:find("▾", 1, true) or l:find("▸", 1, true) then fold = true end
            if l:find("Explain greet module", 1, true) then child = true end
        end
    end
end
RESULT = rows >= 2 and fold and child
LUA
wait_notify_cleared
sleep 0.5
shot sessions
fi # want_shot sessions
fi # NEED_SUB

# ---------------------------------------------------------------- recent features
if want_shot loop-builder || want_shot ask || want_shot goal; then
    if [ "$(q 'vim.api.nvim_get_current_tabpage()')" != "$TAB1" ]; then
        runlua <<'LUA'
vim.cmd("tabnext")
LUA
        sleep 0.5
    fi
    # Close the :PiSessions float left open by the sessions shot (its float
    # window is not owned by the side-panel registry, so close it explicitly).
    runlua <<'LUA'
local Sessions = require("pi.ui.sessions")
Sessions.close()
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    local ft = vim.bo[vim.api.nvim_win_get_buf(w)].filetype
    if c.relative ~= "" and (ft == "pi-sessions" or ft == "pi-task-output") then
        pcall(vim.api.nvim_win_close, w, true)
    end
end
LUA
    sleep 0.5

    if want_shot loop-builder; then
        log "opening the Loop Builder (:PiLoop form)"
        runlua <<'LUA'
vim.cmd("PiLoop form")
LUA
        wait_lua "Loop Builder float opens" 20 <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-loop-form" then
        RESULT = true return
    end
end
RESULT = false
LUA
        wait_lua "Loop Builder has focus" 5 <<'LUA'
RESULT = vim.bo[0].filetype == "pi-loop-form"
LUA
        sleep 0.4
        # Fill a realistic example with the form's own keys: Interval 15m,
        # Max rounds 5, Prompt "check the test suite and summarize failures".
        send j
        send Return
        sleep 0.4
        send ctrl+u
        type_text "15m"
        send Return
        sleep 0.7
        wait_lua "Loop Builder regains focus after interval" 5 <<'LUA'
RESULT = vim.bo[0].filetype == "pi-loop-form"
LUA
        send j j j
        send Return
        sleep 0.4
        type_text "5"
        send Return
        sleep 0.7
        wait_lua "Loop Builder regains focus after max" 5 <<'LUA'
RESULT = vim.bo[0].filetype == "pi-loop-form"
LUA
        send j j j
        send Return
        sleep 0.4
        type_text "check the test suite and summarize failures"
        send Return
        sleep 0.7
        wait_lua "Loop Builder regains focus after prompt" 5 <<'LUA'
RESULT = vim.bo[0].filetype == "pi-loop-form"
LUA
        # Highlight the action row so the hint line shows what s/<CR> will do.
        send j
        sleep 0.4
        shot loop-builder
        log "closing the Loop Builder with <Esc>"
        send Escape
        wait_lua "Loop Builder closes" 10 <<'LUA'
RESULT = true
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "pi-loop-form" then
        RESULT = false break
    end
end
LUA
        sleep 0.4
    fi

    if want_shot ask; then
        log "opening the ask float (real pi.ui.ask questionnaire)"
        # Same `__pi_ask__` wire payload the bundled ask extension sends via
        # ctx.ui.select; opened directly so no model turn is spent on it.
        runlua <<'LUA'
local Ask = require("pi.ui.ask")
local payload = vim.json.encode({
    v = 1,
    questions = {
        {
            id = "scope",
            header = "Scope",
            question = "Which part of greet.lua should the docstring cover?",
            options = {
                { label = "Function only", description = "Document M.greet's parameters and return value" },
                { label = "Whole module", description = "Add a module-level comment above local M" },
            },
        },
        {
            id = "tests",
            header = "Tests",
            question = "Should I add a test for the greeting format?",
            options = {
                { label = "Yes, add one", description = "Create tests/greet_spec.lua" },
                { label = "No, skip tests", description = "Keep the change to greet.lua" },
            },
        },
        {
            id = "style",
            header = "Style",
            question = "Which LuaDoc tag style do you prefer?",
            options = {
                { label = "LuaLS", description = "---@param and ---@return annotations" },
                { label = "Plain prose", description = "Short --- comments with backticks" },
            },
        },
    },
})
local req, err = Ask.decode(payload)
if req then
    Ask.open(req, { on_done = function() end })
end
LUA
        wait_lua "ask float opens" 20 <<'LUA'
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-ask" then
        RESULT = true return
    end
end
RESULT = false
LUA
        sleep 0.5
        # Answer question 1 so the chip row shows a completed question and the
        # second question is current.
        send 1
        wait_lua "ask advances to question 2" 5 <<'LUA'
local found = false
for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    local b = vim.api.nvim_win_get_buf(w)
    if c.relative ~= "" and vim.bo[b].filetype == "pi-ask" then
        for _, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
            if l:find("Should I add a test", 1, true) then found = true end
        end
    end
end
RESULT = found
LUA
        sleep 0.4
        shot ask
        log "cancelling the ask float with <Esc>"
        send Escape
        wait_lua "ask float closes" 10 <<'LUA'
RESULT = true
for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "pi-ask" then
        RESULT = false break
    end
end
LUA
        sleep 0.4
    fi

    if want_shot goal; then
        log "starting a real goal (pi.goal_start -> bundled goal extension)"
        # Stop the demo sleep task and close the Tasks and manually opened empty
        # Todo panels so the Goal panel is the only panel in the right column and
        # shows the whole goal state (status, budget, verdict and history).
        runlua <<'LUA'
local T = require("pi.tasks")
for _, task in ipairs(T.list()) do
    if task.status == "running" and type(task.command) == "string" and task.command:find("sleep 300", 1, true) then
        pcall(T.stop, task.id)
    end
end
require("pi.ui.tasks").close()
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-todo" then
        pcall(vim.cmd, "PiTodo")
        break
    end
end
LUA
        sleep 0.4
        runlua <<'LUA'
-- Give the panel enough room to show the verdict and history in one screen
-- (the default 0.4 height keeps them below the fold).
local panel = require("pi.config").options.goal.panel
panel.width = 0.28
panel.height = 0.78
_G.__pi_demo_goal_started = require("pi").goal_start({
    objective = "Summarize greet.lua (a Lua module whose M.greet(name) returns 'Hello, ' .. name .. '!') in one sentence. Do not call any tools or edit files.",
    done_when = "Reply names M.greet",
    turns = 3,
    verify = "test -f greet.lua",
})
LUA
        if [ "$(q 'tostring(_G.__pi_demo_goal_started == true)')" != "true" ]; then
            die "pi.goal_start did not send the goal command"
        fi
        wait_lua "goal state mirrors from the backend" 30 <<'LUA'
local g = require("pi").goal_status()
RESULT = g ~= nil
LUA
        wait_lua "Goal panel opens" 20 <<'LUA'
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "pi-goal" then
        RESULT = true return
    end
end
RESULT = false
LUA
        # A goal turn is told to keep its session-dir plan file current, so the
        # model may call write on that plan file; if the bundled demo
        # permission extension intercepts it with the real diff review, accept
        # those reviews with
        # the real <leader>da key so the goal can settle, and keep an overall
        # deadline for the whole settlement (turn + evaluator).
        goal_deadline=$(( $(date +%s) + 200 ))
        while :; do
            state="$(q '(function() local g = require("pi").goal_status() return g and tostring(g.status) or "" end)()')"
            case "$state" in
                achieved | paused | blocked) break ;;
            esac
            if [ "$(q 'require("pi.ui.diff").is_open()')" = "true" ]; then
                log "  goal turn opened a diff review (plan file); accepting with <leader>da"
                for attempt in 1 2 3 4; do
                    [ "$(q 'require("pi.ui.diff").is_open()')" = "true" ] || break
                    send comma d a
                    for i in $(seq 1 20); do
                        [ "$(q 'require("pi.ui.diff").is_open()')" = "false" ] && break
                        sleep 0.25
                    done
                done
                if [ "$(q 'require("pi.ui.diff").is_open()')" = "true" ]; then
                    runlua <<'LUA'
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local wb = vim.wo[w].winbar or ""
    if wb:find("PROPOSED", 1, true) then
        vim.api.nvim_set_current_win(w)
        break
    end
end
LUA
                    send comma d a
                    sleep 1
                fi
                sleep 0.5
            fi
            if [ "$(date +%s)" -ge "$goal_deadline" ]; then
                log "  WARNING: goal still active at the deadline; capturing its current state"
                break
            fi
            sleep 0.5
        done
        wait_notify_cleared
        sleep 0.6
        # Scroll the chat to the goal turn so the shot pairs the panel with the
        # goal-triggered turn behind it.
        runlua <<'LUA'
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local b = vim.api.nvim_win_get_buf(w)
    if vim.bo[b].filetype == "pi-chat-history" then
        local last = vim.api.nvim_buf_line_count(b)
        if last > 1 then
            vim.api.nvim_win_set_cursor(w, { last, 0 })
            vim.api.nvim_win_call(w, function() vim.cmd("normal! zb") end)
        end
    end
end
LUA
        sleep 0.4
        log "  goal state: $(q '(function() local g = require("pi").goal_status() if not g then return "none" end return tostring(g.status) .. " turns " .. tostring(g.turns_used) .. "/" .. tostring(g.max_turns) end)()')"
        shot goal
    fi
fi

log "captured: $(for _s in $SELECTED; do printf '%s ' "$_s"; done)"
log "SUMMARY: $(date +%H:%M:%S) done"
