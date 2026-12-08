-- Hermetic agent-dir isolation for specs that touch pi's on-disk session state.
--
-- WHY THIS EXISTS: pi groups session files by the working directory a session
-- runs in (`History.get_sessions_dir(cwd)` → `<agent_dir>/sessions/<encoded-cwd>/`),
-- and the sub-session manifest / batch files live in that same directory
-- (`Manifest.path`, `Batch.path`). A spec that switches Neovim's cwd to a
-- `tempname()` and then reaches a manifest or batch save therefore creates a
-- NEW workspace directory in the REAL `~/.pi/agent/sessions` — one per temp cwd,
-- never cleaned up, and read by every later startup scan. Measured on the
-- author's tree (2026-12): 10,049 workspace dirs, 9,753 of them `--tmp-nvim.…--`
-- leftovers from this suite; `session_worktree_spec` alone adds 22 of them per
-- run and `resume_continue_worktree_spec` 3 (plus the current checkout's own
-- workspace dir in both cases).
--
-- The fix is the pattern the hermetic e2e scripts already use (G17/G18): point
-- `PI_CODING_AGENT_DIR` at a fresh temp dir for the duration of the spec and
-- restore it afterwards. `History.get_agent_dir()` reads the env var (and
-- `Config.options.agent_dir`) at CALL time (G20), so no module has to be
-- reloaded — and a spec that runs `Config.setup({})` afterwards is fine too,
-- because it leaves `agent_dir` nil and the env var keeps winning.
--
-- Usage — the FIRST statement of the spec file, before any `require("pi…")`
-- (so even a module that captured the dir at load time would capture the temp
-- one):
--
--     local isolate_env = require("isolate_env")
--     local iso = isolate_env.setup()
--
--     local Config = require("pi.config")
--     -- … the spec …
--
--     describe("…", function()
--         after_each(function()
--             isolate_env.check(iso) -- the guard, per test (plenary has no after_all)
--         end)
--     end)
--
-- Cleanup (temp dir removal) is registered on `VimLeave` by `setup()` — after
-- every `VimLeavePre` handler the plugin registered, so the session bookkeeping
-- those handlers write still lands in the temp dir — and the env is deliberately
-- never restored at exit. A script without the plenary harness (an `*_e2e.lua`)
-- can call `isolate_env.teardown(iso)` explicitly instead.
--
-- The guard: `setup()` snapshots the real sessions directory's mtime and entry
-- count; `check()` asserts that no temp-shaped workspace directory appeared
-- there meanwhile. It is a NO-OP when the spec was already isolated (no temp dir
-- handed out, nothing counted) and when there is no real agent dir at all (CI),
-- so it can never be the reason a green suite goes red — and it costs one
-- `fs_stat` on the fast path. What it catches is isolation that is silently
-- INEFFECTIVE (a module that resolves the agent dir before `setup()` runs, or
-- one that hardcodes `~/.pi/agent`), which no assertion about the temp dir can
-- see. Only directories derived from THIS process's `tempname()` root are
-- attributed to the spec, so a concurrent `make test` on another checkout —
-- which really does create its own temp workspaces here — cannot make it red.

local M = {}

--- `PI_CODING_AGENT_DIR` value `setup()` installed for the current handle.
---@type string?
local installed_env = nil

--- Real agent dir the guard protects. Never written to.
---@return string
local function real_agent_dir()
    return vim.fn.expand("~/.pi/agent")
end

--- Workspace directories inside a directory (one readdir, no per-entry stat).
---@param dir string
---@return string[]
local function list_workspaces(dir)
    if vim.fn.isdirectory(dir) == 0 then
        return {}
    end
    local ok, names = pcall(vim.fn.readdir, dir)
    if not ok or type(names) ~= "table" then
        return {}
    end
    return names
end

--- Directory mtime identity, `nil` when the directory does not exist.
---@param dir string
---@return string?
local function dir_stamp(dir)
    local stat = vim.uv.fs_stat(dir)
    if not stat or not stat.mtime then
        return nil
    end
    return string.format("%d.%09d", stat.mtime.sec, stat.mtime.nsec or 0)
end

--- Encode a cwd the way pi does (`/tmp/x/y` → `--tmp-x-y--`), used to build the
--- prefix probe below.
---@param cwd string
---@return string
local function encode_cwd(cwd)
    return "--" .. cwd:gsub("^[\\/]", ""):gsub("[\\/:]", "-")
end

--- Encoded prefix of THIS process's `tempname()` root (`--tmp-nvim.<user>-<rand>-`).
---
--- Neovim hands out `/tmp/nvim.<user>/<rand>/<n>`, so every directory a spec
--- creates from `tempname()` shares one encoded prefix — which is what makes the
--- guard attributable on a machine where other `make test` runs are creating
--- their own temp workspaces in the same real agent dir at the same time. The
--- trailing `-` is the separator before any sub-path
--- (`--tmp-nvim.yuez-ab12cd-3-tab--`), so a sibling process whose random part
--- merely starts with ours cannot match.
---@return string
local function own_temp_prefix()
    local probe = vim.fs.normalize(vim.fn.tempname())
    local root = vim.fn.fnamemodify(probe, ":h")
    return encode_cwd(root) .. "-"
end

---@class pi.TestsIsolation
---@field root string temp root holding the redirected agent dir ("" when already isolated)
---@field agent_dir string `PI_CODING_AGENT_DIR` the spec runs against
---@field already_isolated boolean true when the caller had isolated itself already (guard is a no-op)
---@field saved_env string? previous `PI_CODING_AGENT_DIR`, restored on teardown
---@field real_sessions_dir string real sessions dir the guard watches
---@field own_prefix string encoded prefix of this process's tempname() root
---@field baseline_stamp string? sessions-dir mtime at setup (nil: nothing to guard)
---@field baseline_count integer workspace-dir count at setup
---@field baseline_entries table<string, boolean>? name set, for naming the offenders
---@field active boolean

--- Isolate this spec from the real agent dir.
---
--- Creates one temp root and points `PI_CODING_AGENT_DIR` at `<root>/agent`,
--- then registers the `VimLeavePre` cleanup. Does NOT touch an agent dir the
--- caller already redirected — an already-hermetic spec stays untouched and the
--- guard stays a no-op.
---@return pi.TestsIsolation handle to pass to `check` / `teardown`
function M.setup()
    local saved_env = vim.env.PI_CODING_AGENT_DIR
    local real = real_agent_dir()
    local Config = require("pi.config")
    local opt = Config.options.agent_dir

    local already = false
    if type(saved_env) == "string" and saved_env ~= "" and saved_env ~= real then
        already = true
    elseif type(opt) == "string" and opt ~= "" and opt ~= real then
        already = true
    end

    if already then
        local resolved = saved_env
        if type(opt) == "string" and opt ~= "" then
            resolved = opt
        end
        ---@type pi.TestsIsolation
        return {
            root = "",
            agent_dir = resolved or "",
            already_isolated = true,
            saved_env = saved_env,
            real_sessions_dir = real .. "/sessions",
            own_prefix = own_temp_prefix(),
            baseline_stamp = nil,
            baseline_count = 0,
            baseline_entries = nil,
            active = false,
        }
    end

    local root = vim.fs.normalize(vim.fn.tempname())
    vim.fn.mkdir(root, "p")
    local agent_dir = root .. "/agent"
    vim.fn.mkdir(agent_dir, "p")
    vim.env.PI_CODING_AGENT_DIR = agent_dir
    installed_env = agent_dir

    local real_sessions_dir = real .. "/sessions"
    local entries = list_workspaces(real_sessions_dir)
    local stamp = dir_stamp(real_sessions_dir)
    ---@type table<string, boolean>?
    local name_set = nil
    if stamp and #entries > 0 then
        name_set = {}
        for _, name in ipairs(entries) do
            name_set[name] = true
        end
    end

    ---@type pi.TestsIsolation
    local iso = {
        root = root,
        agent_dir = agent_dir,
        already_isolated = false,
        saved_env = saved_env,
        real_sessions_dir = real_sessions_dir,
        own_prefix = own_temp_prefix(),
        baseline_stamp = stamp,
        baseline_count = #entries,
        baseline_entries = name_set,
        active = true,
    }

    -- plenary's busted has no `after_all`, so the temp-dir removal rides the
    -- process exit. It runs on `VimLeave`, i.e. AFTER every `VimLeavePre` handler
    -- the plugin itself registered (`Sessions` stops each RPC there, and that
    -- shutdown path writes bookkeeping for the session's cwd): restoring
    -- `PI_CODING_AGENT_DIR` any earlier would send exactly that write back into
    -- the user's real agent dir — measured, `subsessions_new_session_spec`
    -- created `<home>/.pi/agent/sessions/--…-startup-10x--/.pi2-subsessions.json`
    -- after a `VimLeavePre` restore. The env is therefore never restored at exit
    -- (the process is going away anyway), only by an explicit `teardown`.
    -- The ASSERTION does not ride the exit either (an error inside an autocmd
    -- cannot fail the spec) — that is `M.check`, called from `after_each`.
    pcall(vim.api.nvim_create_autocmd, "VimLeave", {
        once = true,
        desc = "isolate_env: drop the temp agent dir after the plugin's shutdown writes",
        callback = function()
            if iso.root ~= "" then
                pcall(vim.fn.delete, iso.root, "rf")
            end
        end,
    })

    return iso
end

--- Restore the environment and delete the temp root. Idempotent.
---
--- For a script that keeps running after the spec (an `*_e2e.lua`); a plenary
--- spec lets the `VimLeave` hook drop the root instead, because restoring the env
--- before the plugin's own shutdown writes would defeat the isolation.
---@param iso pi.TestsIsolation?
function M.teardown(iso)
    if type(iso) ~= "table" or not iso.active then
        return
    end
    iso.active = false
    if installed_env ~= nil and vim.env.PI_CODING_AGENT_DIR == installed_env then
        if iso.saved_env == nil then
            vim.env.PI_CODING_AGENT_DIR = nil
        else
            vim.env.PI_CODING_AGENT_DIR = iso.saved_env
        end
    end
    installed_env = nil
    if iso.root ~= "" then
        pcall(vim.fn.delete, iso.root, "rf")
    end
end

--- Assert this spec added no workspace directory to the REAL agent dir.
---
--- Fast path when the directory's mtime is unchanged (nothing was created or
--- removed): one `fs_stat`, no `readdir`. When something did change, a new
--- workspace whose encoded name is a temporary path is a failure; a real project
--- path (a concurrent pi session) is reported as a note, never failed.
---@param iso pi.TestsIsolation? handle from `setup`
function M.check(iso)
    if type(iso) ~= "table" or iso.already_isolated or not iso.baseline_stamp then
        return
    end
    local dir = iso.real_sessions_dir
    if dir_stamp(dir) == iso.baseline_stamp then
        return
    end
    local entries = list_workspaces(dir)
    if #entries == iso.baseline_count then
        return
    end
    local known = iso.baseline_entries or {}
    local offenders = {}
    local foreign = {}
    for _, name in ipairs(entries) do
        if not known[name] then
            -- Only dirs derived from THIS process's tempname() root are ours:
            -- another `make test` running concurrently creates its own temp
            -- workspaces here, and a real pi session creates a project one.
            if vim.startswith(name, iso.own_prefix) then
                offenders[#offenders + 1] = name
            else
                foreign[#foreign + 1] = name
            end
        end
    end
    if #foreign > 0 then
        io.write(
            string.format(
                "isolate_env: note — %d new workspace dir(s) appeared in %s during the spec, none from this "
                    .. "process's temp root (concurrent run or real session), e.g. %s\n",
                #foreign,
                dir,
                table.concat(foreign, ", ", 1, math.min(#foreign, 3))
            )
        )
    end
    if #offenders > 0 then
        error(
            string.format(
                "isolate_env (G17): this spec wrote into the REAL agent dir — %d new temp workspace dir(s) under "
                    .. "%s: %s\n"
                    .. "The isolation did not take effect: call isolate_env.setup() BEFORE requiring pi modules "
                    .. "and make sure no code path hardcodes ~/.pi/agent.",
                #offenders,
                dir,
                table.concat(offenders, ", ", 1, math.min(#offenders, 5))
            ),
            0
        )
    end
end

return M
