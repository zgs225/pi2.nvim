--- Background metadata fill for the progressive `:PiResume` picker.
---
--- `:PiResume` draws its rows immediately from `History.list_fast` (cache hits
--- plus header-only entries carrying `_pending = true`), then fills the first
--- message and display name in the background. This module owns that fill:
---
---   * one global FIFO drain queue and one uv timer (fast-event callback ->
---     `vim.schedule` main-loop work, so `History.parse`/`vim.json` never run
---     in a fast event);
---   * a bounded chunk budget of `CHUNK_BUDGET_MS` per tick, always processing
---     at least one path so progress cannot stall on a slow file;
---   * per-path deduplication across entries and jobs: a shared transcript is
---     parsed once and the result applied to every waiting session table;
---   * per-job throttled `on_update(changed_count)` callbacks (at most every
---     `UPDATE_INTERVAL_MS`, plus one final call when the job finishes) and
---     best-effort cache persistence (on job completion and periodically).
---
--- The drain continues even when the picker is closed: parsing the remaining
--- entries warms `pi.sessions.history_cache` for the next resume.

local History = require("pi.sessions.history")
local HistoryCache = require("pi.sessions.history_cache")

local M = {}

--- Work budget per timer tick (milliseconds). The loop always processes at
--- least one path, even when that path alone exceeds the budget.
local CHUNK_BUDGET_MS = 8
--- Minimum interval between `on_update` calls of one job.
local UPDATE_INTERVAL_MS = 100
--- Interval for saving dirty caches while a long fill is still running.
local PERIODIC_SAVE_MS = 1000

local uv = vim.uv

---@class pi.HistoryFillEntry
---@field path string Transcript file to resolve.
---@field session pi.SessionInfo Live session table updated in place.
---@field dir string Sessions directory whose cache handle resolves `path`.
---@field job pi.HistoryFillJob Job this entry belongs to.
---@field cancelled? boolean Set when the job was stopped.
---@field applied? boolean Set once this entry's metadata was applied.

---@class pi.HistoryFillJob
---@field remaining integer Entries not yet applied.
---@field done boolean True once every entry was applied (or the job was stopped).
---@field finished boolean Guards the final callback/save against running twice.
---@field stopped? boolean True when cancelled through the handle's `stop()`.
---@field on_update? fun(changed: integer)
---@field pending_changed integer Entries applied since the last `on_update`.
---@field last_update number Monotonic ms timestamp of the last throttled update.
---@field dirs table<string, boolean> Sessions dirs touched by this job.
---@field entries pi.HistoryFillEntry[] Entries owned by this job (for `stop`).

---@class pi.HistoryFillHandle
---@field done fun(): boolean
---@field stop fun()

---@class pi.HistoryFillStats
---@field steps integer Timer ticks that processed work.
---@field max_step_ms number Longest single tick processing duration.
---@field parsed integer `History.parse` calls.
---@field cache_hits integer Metadata resolved from `HistoryCache`.
---@field jobs integer `M.start` calls (including stopped/empty jobs).

--- Monotonic time in milliseconds.
---@return number
local function now_ms()
    return uv.hrtime() / 1e6
end

---@type string[] FIFO of paths waiting to be resolved.
local path_queue = {}
---@type integer Next index in `path_queue`.
local queue_head = 1
---@type table<string, pi.HistoryFillEntry[]> Waiting entries grouped by path.
local pending_paths = {}
---@type integer Number of not-yet-applied entries in the queue.
local pending_entries = 0
---@type table<string, boolean> Caches written since the last periodic save.
local dirty_dirs = {}
---@type table<pi.HistoryFillJob, boolean> Jobs still waiting on entries.
local active_jobs = {}
---@type number Monotonic ms of the last periodic save tick (0 = unset).
local periodic_last = 0
---@type table? Single reusable uv timer handle.
local timer = nil
---@type integer Incremented whenever the timer/generation is abandoned.
local timer_generation = 0
---@type pi.HistoryFillStats
local stats = { steps = 0, max_step_ms = 0, parsed = 0, cache_hits = 0, jobs = 0 }

---@type fun(gen: integer)?
local tick

--- Stop and close the timer handle (no dangling handles when the queue drains).
local function stop_timer()
    timer_generation = timer_generation + 1
    if timer and not timer:is_closing() then
        timer:stop()
        timer:close()
    end
    timer = nil
end

--- Schedule one main-loop tick through the single uv timer.
local function arm_timer()
    if pending_entries <= 0 then
        stop_timer()
        return
    end
    if not timer or timer:is_closing() then
        timer = uv.new_timer()
    end
    local gen = timer_generation
    timer:stop()
    timer:start(0, 0, function()
        if gen ~= timer_generation then
            return
        end
        vim.schedule(function()
            if gen ~= timer_generation then
                return
            end
            if tick then
                tick(gen)
            end
        end)
    end)
end

--- Persist dirty caches for `dirs`, best effort (a failed save never breaks
--- filling; the next completion or periodic tick retries while dirty).
---@param dirs table<string, boolean>
local function save_dirs(dirs)
    for dir in pairs(dirs) do
        if type(dir) == "string" and dir ~= "" then
            pcall(function()
                local cache = HistoryCache.load(dir)
                if cache and cache:is_dirty() then
                    cache:save()
                end
            end)
        end
    end
end

--- Copy the resolved metadata into the live session table in place, preserving
--- `path` (and any worktree fields already attached by the collector). A nil
--- `info` (vanished/corrupt file) still clears `_pending` so the placeholder
--- does not stay forever; the header fields stay as they were read.
---@param session pi.SessionInfo
---@param info pi.SessionInfo?
local function apply_info(session, info)
    if type(session) ~= "table" then
        return
    end
    if type(info) == "table" then
        session.id = info.id
        session.timestamp = info.timestamp
        session.modified = info.modified
        session.first_message = info.first_message
        session.name = info.name
        session.cwd = info.cwd
    end
    session._pending = nil
end

--- Resolve one transcript path: cache hit first, then full parse + cache put,
--- or a plain parse when the file has no stat (vanished/permission oddity).
---@param path string
---@param dir? string
---@return pi.SessionInfo?
local function resolve_info(path, dir)
    local stat = HistoryCache.stat(path)
    local cache = type(dir) == "string" and dir ~= "" and HistoryCache.load(dir) or nil
    local info = nil
    if stat and cache then
        info = cache:get(path, stat)
        if info then
            stats.cache_hits = stats.cache_hits + 1
        end
    end
    if not info and stat then
        info = History.parse(path)
        stats.parsed = stats.parsed + 1
        if info and cache then
            cache:put(path, stat, info)
            if type(dir) == "string" then
                dirty_dirs[dir] = true
            end
        end
    elseif not stat then
        info = History.parse(path)
        stats.parsed = stats.parsed + 1
    end
    return info
end

--- Finish a job: persist its touched caches, then fire its final `on_update`
--- (even with `changed == 0`).
---@param job pi.HistoryFillJob
---@param now number
local function finish_job(job, now)
    if job.finished then
        return
    end
    job.finished = true
    job.done = true
    job.remaining = 0
    active_jobs[job] = nil
    job.entries = {}
    local changed = job.pending_changed
    job.pending_changed = 0
    job.last_update = now
    if next(job.dirs) ~= nil then
        save_dirs(job.dirs)
        job.dirs = {}
    end
    if job.on_update then
        pcall(job.on_update, changed)
    end
end

--- Cancel one job's remaining entries (handle `stop()`); the shared drain
--- keeps serving any other job and stops the timer once nothing is pending.
---@param job pi.HistoryFillJob
local function stop_job(job)
    if job.finished then
        return
    end
    job.stopped = true
    job.finished = true
    job.done = true
    job.remaining = 0
    active_jobs[job] = nil
    for _, entry in ipairs(job.entries) do
        if not entry.cancelled and not entry.applied then
            entry.cancelled = true
            if pending_entries > 0 then
                pending_entries = pending_entries - 1
            end
            local list = pending_paths[entry.path]
            if list then
                for i = #list, 1, -1 do
                    if list[i] == entry then
                        table.remove(list, i)
                        break
                    end
                end
                if #list == 0 then
                    pending_paths[entry.path] = nil
                end
            end
        end
    end
    job.entries = {}
    if pending_entries <= 0 then
        pending_entries = 0
        path_queue = {}
        queue_head = 1
        pending_paths = {}
        dirty_dirs = {}
        periodic_last = 0
        stop_timer()
    end
end

--- Pop the next path that still has waiting entries.
---@return string?
local function pop_path()
    while queue_head <= #path_queue do
        local path = path_queue[queue_head]
        queue_head = queue_head + 1
        if pending_paths[path] ~= nil then
            return path
        end
    end
    return nil
end

tick = function(gen)
    if gen ~= timer_generation then
        return
    end
    if pending_entries <= 0 then
        path_queue = {}
        queue_head = 1
        pending_paths = {}
        dirty_dirs = {}
        periodic_last = 0
        stop_timer()
        return
    end

    local started = now_ms()
    local processed_paths = 0
    while pending_entries > 0 do
        if processed_paths > 0 and (now_ms() - started) >= CHUNK_BUDGET_MS then
            break
        end
        local path = pop_path()
        if not path then
            break
        end
        local entries = pending_paths[path]
        pending_paths[path] = nil
        local active = {}
        for _, entry in ipairs(entries or {}) do
            if not entry.cancelled then
                active[#active + 1] = entry
            end
        end
        if #active > 0 then
            local info = resolve_info(path, active[1].dir)
            local touched = {}
            for _, entry in ipairs(active) do
                entry.applied = true
                apply_info(entry.session, info)
                pending_entries = pending_entries - 1
                local job = entry.job
                if not job.finished then
                    job.pending_changed = job.pending_changed + 1
                    job.remaining = job.remaining - 1
                    touched[job] = true
                end
            end
            local now = now_ms()
            for job in pairs(touched) do
                if job.remaining <= 0 then
                    finish_job(job, now)
                elseif job.pending_changed > 0 and (now - job.last_update) >= UPDATE_INTERVAL_MS then
                    local changed = job.pending_changed
                    job.pending_changed = 0
                    job.last_update = now
                    if job.on_update then
                        pcall(job.on_update, changed)
                    end
                end
            end
        end
        processed_paths = processed_paths + 1
    end

    local elapsed = now_ms() - started
    stats.steps = stats.steps + 1
    if elapsed > stats.max_step_ms then
        stats.max_step_ms = elapsed
    end

    local now = now_ms()
    if periodic_last ~= 0 and (now - periodic_last) >= PERIODIC_SAVE_MS and next(dirty_dirs) ~= nil then
        save_dirs(dirty_dirs)
        dirty_dirs = {}
        periodic_last = now
    end

    if pending_entries > 0 then
        arm_timer()
    else
        path_queue = {}
        queue_head = 1
        pending_paths = {}
        dirty_dirs = {}
        periodic_last = 0
        stop_timer()
    end
end

--- Start filling metadata for a batch of pending picker sessions.
---
--- Each entry is `{ path = string, session = pi.SessionInfo, dir = string }`;
--- `session` is updated in place and `dir` is the sessions directory whose
--- `HistoryCache` handle resolves `path`.
---@param entries { path: string, session: pi.SessionInfo, dir: string }[]
---@param on_update? fun(changed: integer) Called in the main loop, throttled.
---@return pi.HistoryFillHandle handle
function M.start(entries, on_update)
    stats.jobs = stats.jobs + 1
    ---@type pi.HistoryFillJob
    local job = {
        remaining = 0,
        done = false,
        finished = false,
        on_update = on_update,
        pending_changed = 0,
        last_update = now_ms(),
        dirs = {},
        entries = {},
    }
    local count = 0
    for _, spec in ipairs(entries or {}) do
        if type(spec) == "table" and type(spec.path) == "string" and type(spec.session) == "table" then
            local dir = type(spec.dir) == "string" and spec.dir or ""
            ---@type pi.HistoryFillEntry
            local entry = {
                path = spec.path,
                session = spec.session,
                dir = dir,
                job = job,
            }
            job.entries[#job.entries + 1] = entry
            job.remaining = job.remaining + 1
            if dir ~= "" then
                job.dirs[dir] = true
            end
            local list = pending_paths[entry.path]
            if list then
                list[#list + 1] = entry
            else
                pending_paths[entry.path] = { entry }
                path_queue[#path_queue + 1] = entry.path
            end
            pending_entries = pending_entries + 1
            count = count + 1
        end
    end

    local handle = {
        done = function()
            return job.done == true
        end,
        stop = function()
            stop_job(job)
        end,
    }
    if count == 0 then
        finish_job(job, now_ms())
    else
        active_jobs[job] = true
        if periodic_last == 0 then
            periodic_last = now_ms()
        end
        arm_timer()
    end
    return handle
end

--- Test/bench hook: stop the timer, drop every queued job and reset stats.
function M._reset()
    stop_timer()
    for job in pairs(active_jobs) do
        job.finished = true
        job.done = true
        job.remaining = 0
        job.entries = {}
        job.dirs = {}
    end
    active_jobs = {}
    path_queue = {}
    queue_head = 1
    pending_paths = {}
    pending_entries = 0
    dirty_dirs = {}
    periodic_last = 0
    stats = { steps = 0, max_step_ms = 0, parsed = 0, cache_hits = 0, jobs = 0 }
end

--- Test/bench hook: cheap observability of the fill loop.
---@return pi.HistoryFillStats
function M._stats()
    return {
        steps = stats.steps,
        max_step_ms = stats.max_step_ms,
        parsed = stats.parsed,
        cache_hits = stats.cache_hits,
        jobs = stats.jobs,
    }
end

return M
