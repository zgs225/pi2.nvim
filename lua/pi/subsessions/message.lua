--- Mid-run messaging to a *running* sub-session (`message_subagent` host action).

--- A message is only ever injected into a child that is already running.
--- Starting a run stays the job of `dispatch_subagents` (spawn / reuse), which
--- owns batch accounting, settlement and reporting: keeping those apart is what
--- makes messaging unable to introduce a second settlement path for the same
--- child, and it is why an idle or dormant target is refused with a hint to
--- dispatch instead of being revived here.
---
--- Two delivery modes map onto pi's own primitives, so "when does the child see
--- it" is pi's documented boundary, never something this module invents:
---
--- - `steer`  → `{ type = "steer" }`, delivered after the current assistant
---   turn finishes its tool calls and before the next LLM call — a mid-run
---   course correction.
--- - `queue`  → `{ type = "followUp" }`, delivered once the child stops (no
---   more tool calls and no more steering messages).
---
--- Busy detection is "cheap answer first, error as the authority": the session's
--- own `_detached_busy` flag answers the common case with no round trip, and a
--- child the flag calls idle is probed with one `get_state` — never with a bare
--- `prompt`, which would *start* the run this module promises not to start. When
--- the flag says busy but the backend disagrees, pi answers `steer` / `follow_up`
--- with the "already processing" rejection only for a plain `prompt`, so the
--- downgrade path re-sends once as a follow-up and reports the mode it actually
--- used.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")

local M = {}

--- One normalized `message_subagent` request.
---@class pi.SubsessionMessageRequest
---@field target string Child session id (UUID) that must belong to the caller's lineage
---@field message string Message text, already validated against `M.MAX_CHARS`
---@field mode "steer"|"queue" Delivery mode: `steer` at the next LLM call, `queue` when the child stops

--- Characters accepted for one message. Mirrors the order of magnitude of a
--- steering message a human would type; a brief belongs in `dispatch_subagents`.
M.MAX_CHARS = 4000

--- Modes this module accepts, mapped to the pi RPC command they use.
---@type table<string, string>
local MODE_COMMAND = {
    steer = "steer",
    queue = "follow_up",
}

--- pi's rejection for a prompt that arrives while the agent is streaming.
--- Matched loosely (lowercased substring) because the exact sentence is pi's,
--- and it is only ever used to justify one retry as a follow-up.
local BUSY_MARKER = "already processing"

---@param value any
---@return boolean
local function is_nonempty_string(value)
    return type(value) == "string" and value ~= ""
end

--- Validate and normalize a `message_subagent` host request.
---@param params table
---@return pi.SubsessionMessageRequest|nil req
---@return table|nil err
function M.normalize(params)
    if type(params) ~= "table" then
        return nil, { error = "invalid request" }
    end
    local target = params.target
    if not is_nonempty_string(target) then
        return nil, { error = "target required" }
    end
    local message = params.message
    if not is_nonempty_string(message) then
        return nil, { error = "message required" }
    end
    if #message > M.MAX_CHARS then
        return nil, { error = ("message too long (max %d characters)"):format(M.MAX_CHARS) }
    end
    local mode = params.mode
    if mode == nil then
        mode = Config.options.subagent and Config.options.subagent.message_default_mode or "steer"
    end
    if type(mode) ~= "string" or MODE_COMMAND[mode] == nil then
        return nil, { error = "mode must be 'steer' or 'queue'" }
    end
    return { target = target, message = message, mode = mode }
end

--- The RPC command for `mode`.
---
--- Both are addressed commands ("deliver into the run that is already there"),
--- never a bare `prompt`: a prompt on a child that settled in the meantime would
--- start a run, which is exactly what this module refuses to do.
---@param mode "steer"|"queue"
---@param message string
---@return pi.RpcCommand
function M.command(mode, message)
    return { type = MODE_COMMAND[mode], message = message } --[[@as pi.RpcCommand]]
end

--- True when `text` is pi's "agent is already processing" rejection.
---@param text any
---@return boolean
function M.is_busy_rejection(text)
    return type(text) == "string" and text:lower():find(BUSY_MARKER, 1, true) ~= nil
end

--- Per-run message budget for one child.
---
--- The count belongs to a run (`run_generation`): a revive starts a new run and
--- with it a fresh budget, so a long-lived child is not starved by messages it
--- received hours ago. A row written before this feature has neither field and
--- therefore starts at zero.
---@param entry? pi.SubsessionManifestEntry
---@return integer
function M.sent_this_run(entry)
    if type(entry) ~= "table" then
        return 0
    end
    if entry.message_generation ~= entry.run_generation then
        return 0
    end
    local count = entry.message_count_run
    if type(count) ~= "number" or count < 0 then
        return 0
    end
    return count
end

---@param entry? pi.SubsessionManifestEntry
---@param max_per_run integer
---@return table|nil err
function M.check_cap(entry, max_per_run)
    local sent = M.sent_this_run(entry)
    if max_per_run > 0 and sent >= max_per_run then
        return {
            error = ("message limit reached for this run (%d)"):format(max_per_run),
            hint = "wait for the child to settle, steer it less often, or stop it",
        }
    end
    return nil
end

--- Manifest patch recording one accepted message.
---
--- `disposition` is pi's own answer (`queued` / `handled` / `started`): it says
--- the message was *accepted*, never that it was delivered, and the receipt is
--- stored so `list_subagents` can show a message that is still queued when the
--- child settles.
---@param entry? pi.SubsessionManifestEntry
---@param mode "steer"|"queue"
---@param disposition? string
---@param downgraded boolean
---@return table
function M.receipt(entry, mode, disposition, downgraded)
    local patch = {
        last_message_at = Manifest.iso_now(),
        last_message_mode = mode,
        message_count_run = M.sent_this_run(entry) + 1,
        message_generation = type(entry) == "table" and entry.run_generation or nil,
    }
    if is_nonempty_string(disposition) then
        patch.last_message_disposition = disposition
    end
    patch.last_message_downgraded = downgraded and true or Manifest.REMOVE
    return patch
end

--- Send one message to `child`, retrying once as a follow-up if the backend
--- reports the child busy.
---
--- The callback shape is `fun(result: table)`; every failure is a `{ error }`
--- table with an optional self-correcting `hint`, never a thrown error.
---@param child? pi.Session
---@param req pi.SubsessionMessageRequest
---@param entry? pi.SubsessionManifestEntry
---@param cwd? string workspace that owns the child's manifest row
---@param done fun(result: table)
local function deliver(child, req, entry, cwd, done)
    local rpc = type(child) == "table" and child.rpc or nil
    if not rpc or not rpc:is_running() then
        done({
            error = "sub-agent is not running",
            hint = "dispatch_subagents({ target = '…', message = '…' }) starts a run",
        })
        return
    end

    local mode = req.mode
    local downgraded = false
    -- Read the flag through the narrowed reference: `child` may be nil (an id
    -- with no live session), and the analyzer cannot carry the `type(child)`
    -- test below into this line.
    local busy = type(child) == "table" and child._detached_busy == true

    local function finish(disposition)
        local patch = M.receipt(entry, mode, disposition, downgraded)
        Manifest.patch(req.target, patch, cwd)
        done({
            ok = true,
            target = req.target,
            mode = mode,
            disposition = disposition,
            downgraded = downgraded or nil,
        })
    end

    ---@param command pi.RpcCommand
    ---@param on_failure fun(reason: string)
    local function send(command, on_failure)
        local sent = rpc:send(command, function(res)
            res = type(res) == "table" and res or {}
            if res.success then
                local data = type(res.data) == "table" and res.data or {}
                finish(data.disposition or "queued")
                return
            end
            local reason = type(res.error) == "string" and res.error or "unknown error"
            on_failure(reason)
        end)
        if not sent then
            on_failure("rpc channel closed")
        end
    end

    --- Steer, downgrading to a follow-up when the child turns out to be busy.
    --- `steer`/`follow_up` never answer "already processing" (that is `prompt`'s
    --- rejection), so the downgrade exists for the flag-said-busy race where the
    --- child settled between the check and the write: pi then rejects the write
    --- with the generic text and a follow-up is the honest delivery point.
    local function steer_or_downgrade()
        send(M.command("steer", req.message), function(reason)
            if mode == "steer" and M.is_busy_rejection(reason) then
                mode = "queue"
                downgraded = true
                send(M.command("queue", req.message), function(again)
                    done({ error = "message not accepted: " .. again })
                end)
                return
            end
            done({ error = "message not accepted: " .. reason })
        end)
    end

    local function dispatch_mode()
        if mode == "steer" then
            steer_or_downgrade()
            return
        end
        send(M.command("queue", req.message), function(reason)
            done({ error = "message not accepted: " .. reason })
        end)
    end

    if busy then
        dispatch_mode()
        return
    end

    -- The flag says idle. Ask the backend rather than sending a bare prompt: a
    -- plain prompt on an idle child would start the run this module refuses to
    -- start, and the flag can be stale in either direction.
    local probed = rpc:send({ type = "get_state" }, function(res)
        res = type(res) == "table" and res or {}
        local data = type(res.data) == "table" and res.data or {}
        if res.success and data.isStreaming == true then
            dispatch_mode()
            return
        end
        done({
            error = "sub-agent is not running",
            hint = "dispatch_subagents({ target = '…', message = '…' }) starts a run",
        })
    end)
    if not probed then
        done({
            error = "sub-agent is not running",
            hint = "dispatch_subagents({ target = '…', message = '…' }) starts a run",
        })
    end
end

--- Host entry point for the `message_subagent` action.
---
--- `parent` is the parent session the tool ran in; the target is resolved in the
--- *parent's* workspace manifest (and must belong to the parent's lineage), so a
--- stale or foreign id can neither be messaged nor discovered.
---@param parent pi.Session
---@param params table
---@param done? fun(result: table)
---@return table|nil
function M.handle(parent, params, done)
    local function finish(result)
        if done then
            done(result)
        end
        return result
    end

    if type(parent) ~= "table" then
        return finish({ error = "no active session" })
    end

    local req, err = M.normalize(params)
    if not req then
        return finish(err)
    end

    local cwd = Manifest.workspace(parent)
    local lineage = Manifest.lineage_for_session(parent, cwd)
    if lineage == "" then
        lineage = parent.id
    end

    local entry = cwd and Manifest.load(cwd)[req.target] or nil
    if type(entry) ~= "table" or entry.parent_id ~= lineage or not Manifest.is_entry_id(req.target) then
        -- Deliberately the same answer for "unknown" and "another parent's
        -- child": the parent learns nothing about children it does not own.
        return finish({ error = "sub-agent not found" })
    end
    if Manifest.is_loop_round(entry) then
        return finish({
            error = "loop round session is not a sub-agent",
            hint = "dispatch_subagents cannot be used for a loop round; control loops through the loop API instead",
        })
    end

    local subcfg = Config.options.subagent or {}
    local max_per_run = subcfg.max_messages_per_run
    if type(max_per_run) ~= "number" then
        max_per_run = 5
    end
    local cap_err = M.check_cap(entry, max_per_run)
    if cap_err then
        return finish(cap_err)
    end

    local Sessions = require("pi.sessions.manager")
    deliver(Sessions.get_by_id(req.target), req, entry, cwd, finish)
    return nil
end

return M
