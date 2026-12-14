-- Parallel tool calls — statusline `· N tools` suffix and busy-model pushes.
--
-- The spinner annotates the busy line with the running-tool count from N = 2
-- on; nil/0/1 stay unannotated. History pushes the busy model as soon as the
-- displayed tool count changes while a status text is present, without an
-- extra full render when the displayed suffix stays the same.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local StatusLine = require("pi.ui.chat.statusline")

local TAB = 964

local function spinner_text(state)
    local chunks = StatusLine._builtin.spinner(state)
    if chunks == nil then
        return nil
    end
    if type(chunks) == "string" then
        return chunks
    end
    local parts = {}
    for _, chunk in ipairs(chunks) do
        parts[#parts + 1] = chunk[1]
    end
    return table.concat(parts)
end

---@param tools integer?
---@return pi.StatusLineBusy
local function busy(tools)
    return { frame = "-", text = "Working…", elapsed = "", thinking = false, tools = tools }
end

describe("parallel tool calls: statusline tools suffix", function()
    local saved_spinner
    local created

    before_each(function()
        saved_spinner = Config.options.spinner
        created = {}
    end)

    after_each(function()
        Config.options.spinner = saved_spinner
        for _, buf in ipairs(created) do
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
    end)

    it("renders · N tools for busy.tools >= 2 and hides nil/0/1", function()
        for _, n in ipairs({ nil, 0, 1 }) do
            local text = spinner_text({ busy = busy(n) })
            assert.are.equal("-  Working…", text, ("tools=%s must not add a suffix"):format(tostring(n)))
        end
        assert.are.equal("-  Working… · 2 tools", spinner_text({ busy = busy(2) }))
        assert.are.equal("-  Working… · 3 tools", spinner_text({ busy = busy(3) }))
    end)

    it("pushes the running tool count into the busy model promptly", function()
        -- Prevent spinner ticks from masking an emit lag: only tool start/end
        -- may refresh the model during this test.
        Config.options.spinner = { refresh_rate = 100000, frames = { "a" } }
        local h = History.new(TAB)
        created[#created + 1] = h:buf()
        local models = {}
        h:set_status_listener(function(model)
            models[#models + 1] = model and vim.deepcopy(model) or "CLEARED"
        end)

        h:set_status({ type = "agent", text = "Working…" })
        assert.is_true(
            vim.wait(10000, function()
                return type(models[#models]) == "table" and models[#models].text == "Working…"
            end, 5),
            "initial busy model"
        )
        assert.is_nil(models[#models].tools, "no tools running -> no suffix count")
        local initial_emissions = #models

        -- One start keeps the suffix hidden (nil for N=1): no extra render.
        h:on_tool_start("bash", "a", { command = "cmd-a" })
        assert.is_true(
            vim.wait(10000, function()
                return h:running_tool_count() == 1 and h._tool_blocks["a"] ~= nil
            end, 5),
            "first tool registered"
        )
        assert.are.equal(initial_emissions, #models, "0->1 tools does not re-render the statusline")
        assert.is_nil(models[#models].tools)

        -- Second start crosses the >=2 threshold and re-emits promptly.
        h:on_tool_start("bash", "b", { command = "cmd-b" })
        assert.is_true(
            vim.wait(10000, function()
                return h:running_tool_count() == 2 and type(models[#models]) == "table" and models[#models].tools == 2
            end, 5),
            "busy model with tools=2 after two starts"
        )

        -- One end returns to N=1: the model drops the suffix count promptly.
        local before_end = #models
        h:on_tool_end("bash", "b", { content = {} }, false)
        assert.is_true(
            vim.wait(10000, function()
                return h:running_tool_count() == 1
                    and #models > before_end
                    and type(models[#models]) == "table"
                    and models[#models].tools == nil
            end, 5),
            "busy model clears tools after one end"
        )

        -- Last end: running count reaches 0; the displayed model is unchanged
        -- (nil tools), so no extra full render is pushed.
        local after_one_end = #models
        h:on_tool_end("bash", "a", { content = {} }, false)
        assert.is_true(
            vim.wait(10000, function()
                return h:running_tool_count() == 0 and h._tool_blocks["a"].finished
            end, 5),
            "last tool finished"
        )
        vim.wait(50)
        assert.are.equal(after_one_end, #models, "1->0 tools does not re-render the statusline")
        assert.is_nil(models[#models].tools, "no running tools -> no suffix count")
    end)
end)
