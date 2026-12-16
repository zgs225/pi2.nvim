--- Shared display formatting for the statusline and the sub-session viewer.
---
--- The model/provider suffix and the thinking-level label mean the same thing
--- on every surface, so their formatting lives here: the provider alias map and
--- the thinking defaults have exactly one owner. Every function reads the live
--- config at call time (`pi.setup()` may replace the statusline table after
--- this module is loaded).

local M = {}

local Config = require("pi.config")

--- Fallback thinking labels: the level's own lowercase word. A user level
--- override may replace the text (and optionally add an icon/hl).
---@type table<string, string>
local DEFAULT_THINKING_TEXT = {
    off = "off",
    minimal = "minimal",
    low = "low",
    medium = "medium",
    high = "high",
    xhigh = "xhigh",
    max = "max",
}

--- Per-level highlight groups; unknown levels fall back to PiThinking.
---@type table<string, string>
local DEFAULT_THINKING_HLS = {
    off = "PiThinkingOff",
    minimal = "PiThinkingMinimal",
    low = "PiThinkingLow",
    medium = "PiThinkingMedium",
    high = "PiThinkingHigh",
    xhigh = "PiThinkingXhigh",
    max = "PiThinkingMax",
}

--- Trim leading and trailing whitespace.
---@param value string
---@return string
local function trim(value)
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Live `statusline.components` table (empty when setup has not run yet).
---@return table<string, table>
local function components()
    local statusline = Config.options.statusline
    local comps = type(statusline) == "table" and statusline.components
    return type(comps) == "table" and comps or {}
end

--- Resolve the display alias for a provider id.
---
--- The alias map is `statusline.components.model.provider_aliases` and is read
--- at call time. An alias is trimmed and a leading `@` is stripped (the tag
--- adds its own); a blank mapping falls back to the full provider id.
---@param provider string? Provider id from the backend
---@return string? alias nil for a non-string/empty provider
function M.provider_alias(provider)
    if type(provider) ~= "string" then
        return nil
    end
    local id = trim(provider)
    if id == "" then
        return nil
    end

    local model = components().model
    local aliases = type(model) == "table" and model.provider_aliases or nil
    local raw = type(aliases) == "table" and aliases[id] or nil
    if type(raw) ~= "string" then
        return id
    end

    local alias = trim(trim(raw):gsub("^@+", ""))
    if alias == "" then
        return id
    end
    return alias
end

--- Render an `@alias` tag, optionally qualified with an endpoint host
--- (`@alias:host`). A blank host (or nil) keeps the bare alias.
---@param alias string? Normalized provider alias
---@param host string? Endpoint host from the model's base URL
---@return string? tag nil when the alias is missing or blank
function M.provider_tag(alias, host)
    if type(alias) ~= "string" then
        return nil
    end
    local name = trim(trim(alias):gsub("^@+", ""))
    if name == "" then
        return nil
    end

    local tag = "@" .. name
    if type(host) == "string" then
        local endpoint = trim(host)
        if endpoint ~= "" then
            tag = tag .. ":" .. endpoint
        end
    end
    return tag
end

--- Provider suffix appended directly to the model id (`@alias` or
--- `@alias:host`). nil when the provider is unusable.
---@param provider string? Provider id from the backend
---@param host string? Endpoint host from the model's base URL
---@return string? suffix
function M.provider_suffix(provider, host)
    local alias = M.provider_alias(provider)
    if not alias then
        return nil
    end
    return M.provider_tag(alias, host)
end

--- Display text and highlight for a thinking level.
---
--- Defaults are the lowercase level word with no icon, colored per level
--- (`thinking.colored` defaults to true). A top-level `thinking.icon` string
--- adds one prefix to every level; a per-level `icon` overrides it (an explicit
--- empty string suppresses it). `thinking.icon = false` (the shipped default)
--- disables icons.
---@param level string? Thinking level from `get_state`
---@return string display
---@return string hl Highlight group
function M.thinking(level)
    local key = type(level) == "string" and level or ""
    local cfg = components().thinking
    if type(cfg) ~= "table" then
        cfg = {}
    end
    local user_levels = type(cfg.levels) == "table" and cfg.levels or {}
    local level_cfg = type(user_levels[key]) == "table" and user_levels[key] or {}

    local text = level_cfg.text
    if type(text) ~= "string" then
        text = DEFAULT_THINKING_TEXT[key]
        if text == nil then
            text = key
        end
    end

    -- Preserve the old override semantics: an explicit level icon (including
    -- "") suppresses the top-level fallback; otherwise a non-empty top-level
    -- icon applies; false/nil means no icon.
    local icon = level_cfg.icon
    if icon == nil then
        icon = type(cfg.icon) == "string" and cfg.icon ~= "" and cfg.icon or ""
    end
    if type(icon) ~= "string" then
        icon = ""
    end

    local display
    if icon ~= "" and text ~= "" then
        display = icon .. " " .. text
    elseif icon ~= "" then
        display = icon
    else
        display = text
    end

    local hl = level_cfg.hl
    if not hl then
        if cfg.colored ~= false then
            hl = DEFAULT_THINKING_HLS[key] or "PiThinking"
        else
            hl = "PiStatusLine"
        end
    end

    return display, hl
end

return M
