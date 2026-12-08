--- Auto session titles: shared helpers for backend-side title generation.
---
--- The bundled pi extension (extensions/title.ts) names an unnamed session
--- in two phases — a draft after the first turn (turn_index 0) and one
--- refinement when the run settles — and persists each via pi.setSessionName().
--- The backend emits session_info_changed, which the plugin already routes into
--- :PiSessions / :PiResume — no new data channel.
---
--- This module is pure: it publishes the title configuration to a runtime
--- file the extension re-reads on every turn_end event (the process env is
--- frozen at spawn, so live setup() calls apply without respawning the RPC
--- process), and mirrors back what the extension sees. The refinement keys
--- (`refine` / `refine_after_turns`) and `avoid_siblings` travel through the
--- same file and are re-read on agent_settled, so they are equally live.
local M = {}

--- Runtime file conveying the configured title options to already-spawned
--- RPC processes, as JSON:
--- {"enabled":bool,"maxChars":number,"maxWidth":number,"lang":string|null,
---  "model":string|null,"refine":bool,"refineAfterTurns":number,
---  "avoidSiblings":number}.
--- The PID is part of the name because stdpath("run") is per-user, not
--- per-process: without it two concurrently running nvim instances would
--- clobber each other's title config.
---@return string
function M.state_path()
    if state_path_override then
        return state_path_override
    end
    return vim.fn.stdpath("run") .. "/pi2nvim-title-config-" .. tostring(vim.fn.getpid())
end

--- Override the state file path (tests).
---@param path string?
function M._set_path(path)
    state_path_override = path
end

--- Publish (or clear) the configured title options for the extension.
--- Always writes the file: an explicit `enabled = false` must reach the
--- extension so live setup() calls disable generation without a respawn.
---@param cfg pi.TitleConfig?
function M.publish(cfg)
    local path = M.state_path()
    cfg = cfg or {}
    local payload = vim.json.encode({
        enabled = cfg.enabled ~= false,
        maxChars = type(cfg.max_chars) == "number" and cfg.max_chars or 40,
        maxWidth = type(cfg.max_width) == "number" and cfg.max_width > 0 and cfg.max_width or 32,
        lang = type(cfg.lang) == "string" and cfg.lang ~= "" and cfg.lang or nil,
        model = type(cfg.model) == "string" and cfg.model ~= "" and cfg.model or nil,
        refine = cfg.refine ~= false,
        refineAfterTurns = type(cfg.refine_after_turns) == "number" and math.max(0, cfg.refine_after_turns) or 2,
        avoidSiblings = type(cfg.avoid_siblings) == "number" and math.max(0, cfg.avoid_siblings) or 12,
    })
    local f = io.open(path, "w")
    if f then
        f:write(payload)
        f:close()
    end
end

--- The published title options, if the file exists (mirrors what the
--- extension sees).
---@return { enabled: boolean, maxChars: integer, maxWidth: integer, lang: string?, model: string?, refine: boolean, refineAfterTurns: number, avoidSiblings: number }?
function M.published()
    local f = io.open(M.state_path(), "r")
    if not f then
        return nil
    end
    local content = f:read("*a") or ""
    f:close()
    local ok, decoded = pcall(vim.json.decode, content)
    if not ok or type(decoded) ~= "table" then
        return nil
    end
    return {
        enabled = decoded.enabled ~= false,
        maxChars = type(decoded.maxChars) == "number" and decoded.maxChars or 40,
        maxWidth = type(decoded.maxWidth) == "number" and decoded.maxWidth > 0 and decoded.maxWidth or 32,
        lang = type(decoded.lang) == "string" and decoded.lang ~= "" and decoded.lang or nil,
        model = type(decoded.model) == "string" and decoded.model ~= "" and decoded.model or nil,
        refine = decoded.refine ~= false,
        refineAfterTurns = type(decoded.refineAfterTurns) == "number" and math.max(0, decoded.refineAfterTurns) or 2,
        avoidSiblings = type(decoded.avoidSiblings) == "number" and math.max(0, decoded.avoidSiblings) or 12,
    }
end

---@type string?
local state_path_override = nil

return M
