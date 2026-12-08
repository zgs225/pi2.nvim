--- Backend prewarming.
---
--- Measured on the author's machine, the `pi --mode rpc` child takes 1.3-2.8 s
--- from exec to its first `get_state` reply (bun boot ~750-900 ms, pi core
--- ~200 ms, the bundled TS extensions ~550-820 ms), while the chat UI is
--- interactive in ~110-150 ms. That boot cost used to land on the keypress
--- that opens the agent. Spawning the process starts no turn and creates no
--- session file — the first `get_state` of a warm process answers in 7.8 ms —
--- so paying it at startup costs one idle `pi` child and nothing in the user's
--- session history.
---
--- `setup()` (called from `pi.setup()`) arms the spawn; `take()` hands the warm
--- `pi.Rpc` to the session layer, once, for the same tab and cwd. An unadopted
--- process is stopped by `UNUSED_TTL_MS` or at `VimLeavePre`; an adopted one
--- belongs to its session and is never touched by this module again.
---
--- Startup cost (AGENTS.md's hard budget): `require("pi.prewarm")` + `setup()`
--- measure 0.8 ms on the startup path (headless, `uv.hrtime`, `pi.config`
--- already loaded), and a live re-setup is 0.000 ms. Everything that costs real
--- time — the module graph `pi.rpc` pulls in, the process itself — happens in the
--- deferred spawn, after the editor is interactive.

local Config = require("pi.config")
local Rpc = require("pi.rpc")

local M = {}

--- How long an unadopted warm process may live, in milliseconds.
---
--- A warm backend is a full `pi` process — measured 90 MB RSS with no
--- extensions and 137 MB with pi.nvim's own ten (peak 174 MB) — sitting idle,
--- so a user who starts Neovim and never opens the
--- agent must not leak one for the lifetime of the editor. Two minutes is long
--- enough for "open nvim, read something, then open the agent" — the case
--- prewarming exists for — and short enough that a forgotten prewarm is gone
--- before it can be noticed in a process list.
M.UNUSED_TTL_MS = 120000

--- Autocmd group of the two hooks this module installs.
local AUGROUP = "pi-prewarm"

---@class pi.PrewarmEntry A warm process no session has adopted yet.
---@field rpc pi.Rpc
---@field cwd string Directory the process was spawned in (pi resolves project
--- settings, tool paths and session storage from it)
---@field timer? uv.uv_timer_t The `UNUSED_TTL_MS` timer; held here so libuv
--- cannot collect it (G26)

--- Warm processes keyed by tabpage handle; an adopted one is removed.
---@type table<pi.TabId, pi.PrewarmEntry>
local warm = {}

--- The pending VimEnter-delay spawn, held at module scope so libuv cannot
--- collect its timer (G26).
---@type uv.uv_timer_t?
local spawn_timer = nil

---@type boolean
local vim_enter_autocmd_installed = false

---@type boolean
local leave_autocmd_installed = false

--- Stop and close a timer this module owns. Safe on an already fired/closed
--- timer (`vim.defer_fn` closes its own).
---@param timer? uv.uv_timer_t
local function close_timer(timer)
    if not timer then
        return
    end
    pcall(timer.stop, timer)
    if not timer:is_closing() then
        pcall(timer.close, timer)
    end
end

--- Forget the warm entry of `tab` without touching its process, so an adopted
--- rpc can never be stopped by this module.
---@param tab pi.TabId
local function release(tab)
    local entry = warm[tab]
    if not entry then
        return
    end
    warm[tab] = nil
    close_timer(entry.timer)
end

--- Drop (and stop) the warm process of `tab`, if it is still unadopted.
---@param tab pi.TabId
local function stop_entry(tab)
    local entry = warm[tab]
    if not entry then
        return
    end
    release(tab)
    if entry.rpc:is_running() then
        pcall(entry.rpc.stop, entry.rpc)
    end
end

--- Stop every unadopted warm process.
local function stop_all()
    for _, tab in ipairs(vim.tbl_keys(warm)) do
        stop_entry(tab)
    end
end

--- The configured prewarm policy, read at call time (G20) and normalised to the
--- default when the value is unknown — the way the other enum options are read
--- (`reload.mode`, `user_message_align`).
---@return "vim_enter"|"on_first_open"|"off"
local function policy()
    local startup = Config.options.startup or {}
    local mode = startup.prewarm
    if mode == "on_first_open" or mode == "off" then
        return mode
    end
    return "vim_enter"
end

--- The configured start delay in milliseconds (negative/garbage = 0).
---@return integer
local function delay_ms()
    local startup = Config.options.startup or {}
    local delay = tonumber(startup.prewarm_delay_ms) or 0
    if delay < 0 then
        delay = 0
    end
    return math.floor(delay)
end

--- Symlink-resolving form of a cwd, so `/tmp/x` and `/private/tmp/x` (or a
--- worktree reached through a link) compare equal.
---@param path string
---@return string
local function canonical(path)
    local normalized = vim.fs.normalize(path)
    return vim.uv.fs_realpath(normalized) or normalized
end

--- Can a warm process — which was spawned with no CLI shape at all — serve this
--- request? A child session, a tool allowlist, session bootstrap args
--- (`--fork`/`--session`) or a worktree env all change the process' command
--- line or environment, so adopting a plain one would silently hand the caller
--- a process that is not what it asked for. Empty lists count as unset.
---@param opts pi.PrewarmTakeOpts
---@return boolean
local function compatible(opts)
    if opts.subagent then
        return false
    end
    if type(opts.worktree_path) == "string" and opts.worktree_path ~= "" then
        return false
    end
    if type(opts.tools) == "table" and #opts.tools > 0 then
        return false
    end
    if type(opts.extra_args) == "table" and #opts.extra_args > 0 then
        return false
    end
    return true
end

--- Spawn a warm process for `tab` and arm its `UNUSED_TTL_MS` timer.
---@param tab? pi.TabId defaults to the current tab
---@return pi.Rpc?
local function spawn(tab)
    tab = tab or vim.api.nvim_get_current_tabpage()
    if type(tab) ~= "number" then
        return nil
    end
    local existing = warm[tab]
    if existing then
        return existing.rpc
    end
    -- A tab that already owns a session has its own process, and needs no warm
    -- one. This is the normal lazy-loaded case: `pi.setup()` runs inside the
    -- first `<leader>ap`, so the arm lands in the same keypress that creates the
    -- session — spawning here would leave a second, unadoptable child behind for
    -- the whole TTL. Required lazily to keep this module out of the session
    -- manager's own require graph.
    local ok_sessions, Sessions = pcall(require, "pi.sessions.manager")
    if ok_sessions and type(Sessions) == "table" and type(Sessions.get) == "function" then
        local ok_get, session = pcall(Sessions.get)
        if ok_get and type(session) == "table" and session.attached_tab == tab then
            return nil
        end
    end
    -- A deferred spawn can outlive its tab (:tabclose before the timer fires);
    -- a process for a tab that no session can ever open is pure waste.
    if not vim.api.nvim_tabpage_is_valid(tab) then
        return nil
    end
    local cwd = vim.fn.getcwd()
    local rpc = Rpc.new(tab)
    if not rpc:start({ cwd = cwd }) then
        return nil
    end
    local entry = { rpc = rpc, cwd = cwd } ---@type pi.PrewarmEntry
    warm[tab] = entry
    entry.timer = vim.defer_fn(function()
        entry.timer = nil
        -- `take` released the entry when a session adopted this process; only a
        -- still-unadopted one is stopped here.
        if warm[tab] ~= entry then
            return
        end
        stop_entry(tab)
    end, M.UNUSED_TTL_MS)
    return rpc
end

--- Arm the one-shot delayed spawn (at most one pending at a time).
local function arm_spawn()
    if spawn_timer or warm[vim.api.nvim_get_current_tabpage()] then
        return
    end
    spawn_timer = vim.defer_fn(function()
        spawn_timer = nil
        M._spawn(nil)
    end, delay_ms())
end

--- Cancel a pending spawn.
local function cancel_spawn()
    local timer = spawn_timer
    spawn_timer = nil
    close_timer(timer)
end

--- Install the once-only `VimEnter` hook that arms the spawn.
local function install_vim_enter_autocmd()
    if vim_enter_autocmd_installed then
        return
    end
    vim_enter_autocmd_installed = true
    vim.api.nvim_create_autocmd("VimEnter", {
        group = vim.api.nvim_create_augroup(AUGROUP, { clear = false }),
        once = true,
        desc = "Spawn the warm pi backend for the first tab",
        callback = function()
            -- Re-read the policy at fire time (G20): a setup() call between
            -- startup and VimEnter may have turned prewarming off.
            if policy() ~= "vim_enter" then
                return
            end
            arm_spawn()
        end,
    })
end

--- Install the once-only `VimLeavePre` hook that stops every warm process.
local function install_leave_autocmd()
    if leave_autocmd_installed then
        return
    end
    leave_autocmd_installed = true
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = vim.api.nvim_create_augroup(AUGROUP, { clear = false }),
        desc = "Stop warm pi backends no session adopted",
        callback = function()
            cancel_spawn()
            stop_all()
        end,
    })
end

local function do_setup()
    install_leave_autocmd()
    if policy() ~= "vim_enter" then
        -- "on_first_open" is the pre-prewarm behaviour (nothing is warm until a
        -- session opens) and "off" disables the feature; both cancel a pending
        -- spawn and stop whatever an earlier setup() warmed, so a live re-setup
        -- that turns prewarming off does not leave a process behind.
        cancel_spawn()
        stop_all()
        return
    end
    if warm[vim.api.nvim_get_current_tabpage()] then
        -- Idempotent: a live re-setup must not spawn a second child.
        return
    end
    if vim.v.vim_did_enter == 1 then
        -- setup() ran after startup (a lazy-loaded plugin): VimEnter is behind
        -- us and will not fire again, so arm the delayed spawn directly.
        arm_spawn()
        return
    end
    install_vim_enter_autocmd()
end

--- Arm the warm backend. Called from `pi.setup()` inside a pcall; idempotent,
--- honours `startup.prewarm`, and never throws.
function M.setup()
    local ok, err = pcall(do_setup)
    if not ok then
        pcall(vim.schedule, function()
            require("pi.notify").warn("pi prewarm: " .. tostring(err))
        end)
    end
end

---@class pi.PrewarmTakeOpts The shape of the process the caller is about to
--- start; a prewarmed one is plain (no CLI shape, no worktree env).
---@field cwd? string Workspace the session will run in (default: the current cwd)
---@field worktree_path? string Worktree root; a warm process has none
---@field extra_args? string[] Session bootstrap args (`--fork`/`--session`)
---@field subagent? boolean Plain-language marker (the `pi.RpcStartOpts` spelling)
---@field tools? string[] Child tool allowlist

--- Hand the warm `pi.Rpc` of `tab` to its session, exactly once.
---
--- Returns nil when nothing is warm, when the request needs a process shape a
--- plain prewarm cannot provide, when the warm process died, or when its cwd
--- differs from the requested one — in that last case the process is stopped,
--- because pi resolves project settings, tool paths and session storage from
--- its cwd and a mismatched adoption would run the session in the wrong
--- project. Every rejection except a dead process leaves the entry in place.
---@param tab pi.TabId
---@param opts? pi.PrewarmTakeOpts
---@return pi.Rpc? rpc the adopted warm process, or nil
function M.take(tab, opts)
    if type(tab) ~= "number" then
        return nil
    end
    opts = type(opts) == "table" and opts or {}
    if not compatible(opts) then
        return nil
    end
    local entry = warm[tab]
    if not entry then
        return nil
    end
    local rpc = entry.rpc
    if not rpc:is_running() then
        -- The warm process died (crash, OOM kill, an unusable cwd). Never adopt
        -- a corpse, and drop the entry so a later take() does not retry it.
        release(tab)
        return nil
    end
    local cwd = opts.cwd
    if type(cwd) ~= "string" or cwd == "" then
        cwd = vim.fn.getcwd()
    end
    if canonical(cwd) ~= canonical(entry.cwd) then
        stop_entry(tab)
        return nil
    end
    -- Adopted: forget the entry (its TTL must never stop this process) and hand
    -- the warm Rpc over exactly once.
    release(tab)
    return rpc
end

--- Spawn a warm process for `tab` and return it. Test seam: the VimEnter path
--- calls this with no argument; specs call it directly to place a warm process
--- on a chosen tab without waiting for an event.
---@param tab? pi.TabId
---@return pi.Rpc?
function M._spawn(tab)
    local ok, rpc = pcall(spawn, tab)
    if not ok then
        return nil
    end
    return rpc
end

--- Test hook: forget every warm process (stopping the unadopted ones), cancel
--- pending timers and drop the hooks this module installed. An adopted rpc is
--- no longer tracked here and is left to its session.
function M._reset()
    cancel_spawn()
    stop_all()
    warm = {}
    if vim_enter_autocmd_installed or leave_autocmd_installed then
        pcall(vim.api.nvim_clear_autocmds, { group = AUGROUP })
    end
    vim_enter_autocmd_installed = false
    leave_autocmd_installed = false
end

return M
