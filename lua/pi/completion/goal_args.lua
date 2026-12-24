--- Argument completion for the `/goal` slash-command prompt syntax.
---
--- Pure Lua module: no config/session access, so it is safe to require at
--- startup (same pattern as `pi.completion.loop_args`).

local M = {}

---@class pi.GoalArgCandidate
---@field label string Display label
---@field insert string Insert text
---@field kind "subcommand"|"option"
---@field description string Menu description

---@class pi.GoalArgToken
---@field text string
---@field start_col integer 0-based byte offset of the token start

---@class pi.GoalArgCompletion
---@field items pi.GoalArgCandidate[]
---@field start_col integer 0-based byte offset, replacement start
---@field end_col integer 0-based exclusive end (equal to #before)

---@type string[]
local SUBCOMMAND_ORDER = { "pause", "resume", "clear", "edit", "history", "status" }

---@type table<string, string>
local SUBCOMMAND_DESCRIPTIONS = {
    pause = "Pause the active goal",
    resume = "Resume a paused goal",
    clear = "Clear the current goal",
    edit = "Edit the goal's objective, done condition, turns or verify command",
    history = "Show the goal's verdict history",
    status = "Show the current goal status",
}

---@type string[]
local FLAG_ORDER = { "--done", "--turns", "--tokens", "--cost", "--time", "--verify" }

---@type table<string, boolean>
local FLAG_SET = {
    ["--done"] = true,
    ["--turns"] = true,
    ["--tokens"] = true,
    ["--cost"] = true,
    ["--time"] = true,
    ["--verify"] = true,
}

---@type table<string, string>
local FLAG_DESCRIPTIONS = {
    ["--done"] = "Done-when criterion for the evaluator",
    ["--turns"] = "Turn budget (non-negative integer; 0 = unlimited)",
    ["--tokens"] = "Token budget (non-negative integer; 0 = unlimited)",
    ["--cost"] = "Cost budget in USD (non-negative number; 0 = unlimited)",
    ["--time"] = "Active wall-clock budget (e.g. 90s, 10m, 2h, 1d; 0 = unlimited)",
    ["--verify"] = "Shell command that must pass before the goal is done",
}

---@param value string
---@param prefix string
---@return boolean
local function starts_with_ci(value, prefix)
    return value:lower():sub(1, #prefix) == prefix:lower()
end

---@param before string
---@return pi.GoalArgToken[] completed
---@return pi.GoalArgToken current
local function tokenize_args(before)
    local n = #before
    ---@type pi.GoalArgToken[]
    local tokens = {}
    ---@type pi.GoalArgToken?
    local current = nil
    local i = 6 -- byte after "/goal"; trigger guarantees byte 6 is whitespace
    while i <= n do
        local ch = before:sub(i, i)
        if ch:match("%s") then
            i = i + 1
        else
            local token_start = i
            local chars = {}
            local quote = nil
            while i <= n do
                ch = before:sub(i, i)
                if quote then
                    chars[#chars + 1] = ch
                    if ch == quote then
                        quote = nil
                    end
                    i = i + 1
                elseif ch:match("%s") then
                    break
                elseif ch == '"' or ch == "'" then
                    quote = ch
                    chars[#chars + 1] = ch
                    i = i + 1
                else
                    chars[#chars + 1] = ch
                    i = i + 1
                end
            end
            local token = { text = table.concat(chars), start_col = token_start - 1 }
            if i > n then
                current = token
            else
                tokens[#tokens + 1] = token
            end
        end
    end
    if not current then
        current = { text = "", start_col = n }
    end
    return tokens, current
end

---@param prefix string
---@return pi.GoalArgCandidate[]
local function complete_subcommands(prefix)
    local items = {}
    for _, name in ipairs(SUBCOMMAND_ORDER) do
        if starts_with_ci(name, prefix) then
            items[#items + 1] = {
                label = name,
                insert = name,
                kind = "subcommand",
                description = SUBCOMMAND_DESCRIPTIONS[name],
            }
        end
    end
    return items
end

---@param prefix string
---@param used table<string, boolean>
---@return pi.GoalArgCandidate[]
local function complete_flags(prefix, used)
    local items = {}
    for _, flag in ipairs(FLAG_ORDER) do
        if not used[flag] and starts_with_ci(flag, prefix) then
            items[#items + 1] = {
                label = flag,
                insert = flag .. " ",
                kind = "option",
                description = FLAG_DESCRIPTIONS[flag],
            }
        end
    end
    return items
end

---@param before string
---@return pi.GoalArgCompletion?
function M.complete(before)
    if type(before) ~= "string" or not before:match("^/goal%s") then
        return nil
    end
    local completed, current = tokenize_args(before)
    local used = {}
    local expect_value = false
    for _, token in ipairs(completed) do
        local text = token.text
        if expect_value then
            expect_value = false
        elseif text:sub(1, 2) == "--" then
            local eq = text:find("=", 1, true)
            local flag = eq and text:sub(1, eq - 1) or text
            if not FLAG_SET[flag] then
                return nil
            end
            used[flag] = true
            if not eq then
                expect_value = true
            end
        else
            -- A non-flag token starts the objective; stop argument completion.
            return nil
        end
    end
    if expect_value then
        return nil
    end

    local text = current.text
    if text ~= "" and (text:sub(1, 1) == '"' or text:sub(1, 1) == "'") then
        return nil
    end
    if text:find("=", 1, true) then
        return nil
    end

    local items = {}
    if #completed == 0 then
        for _, item in ipairs(complete_subcommands(text)) do
            items[#items + 1] = item
        end
    end
    for _, item in ipairs(complete_flags(text, used)) do
        items[#items + 1] = item
    end
    if #items == 0 then
        return nil
    end
    return { items = items, start_col = current.start_col, end_col = #before }
end

return M
