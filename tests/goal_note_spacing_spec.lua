-- Chat rendering of the per-goal-turn system note: one blank line above it
-- (unless the history is empty or already ends blank) and none below it, so
-- the note reads as a caption glued to the assistant turn that follows.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")

local NOTE_TEXT = "◎ Goal · turn 1/2"
local NOTE = { { NOTE_TEXT, "PiGoalMessageLabel" } }

local function pump(ms)
    vim.wait(ms or 60, function()
        return false
    end)
end

local function wait_for(pred, what)
    assert.is_true(vim.wait(5000, pred, 5), "timed out waiting for " .. what)
    pump(40)
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function find_row(h, sub)
    for i, line in ipairs(lines_of(h)) do
        if line:find(sub, 1, true) then
            return i
        end
    end
    return nil
end

local function count_rows_with(h, sub)
    local n = 0
    for _, line in ipairs(lines_of(h)) do
        if line:find(sub, 1, true) then
            n = n + 1
        end
    end
    return n
end

local ts = os.time({ year = 2026, month = 8, day = 4, hour = 16, min = 49, sec = 0 }) * 1000

describe("goal note spacing rhythm", function()
    local created = {}
    local saved = {}

    before_each(function()
        created = {}
        saved = {
            render = Config.options.render,
            assistant_render = Config.options.assistant_render,
            show_thinking = Config.options.show_thinking,
            turn_separator = Config.options.turn_separator,
        }
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "classic"
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        require("pi.ui.render")._reset()
    end)

    after_each(function()
        for _, h in ipairs(created) do
            pcall(function()
                h:clear()
            end)
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end
        Config.options.render = saved.render
        Config.options.assistant_render = saved.assistant_render
        Config.options.show_thinking = saved.show_thinking
        Config.options.turn_separator = saved.turn_separator
        require("pi.ui.render")._reset()
    end)

    ---@param tab integer
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        created[#created + 1] = h
        return h
    end

    local function seed_prose(h)
        h:on_agent_start(ts)
        wait_for(function()
            return find_row(h, "16:49") ~= nil
        end, "first assistant label")
        h:on_text_delta("previous turn prose")
        wait_for(function()
            return find_row(h, "previous turn prose") ~= nil
        end, "prose rendered")
        pump(80)
    end

    for _, turn_separator in ipairs({ true, false }) do
        local name = "renders as a caption with one blank above and zero below (turn_separator="
            .. tostring(turn_separator)
            .. ")"
        it(name, function()
            Config.options.turn_separator = turn_separator
            local h = new_history(1960 + (turn_separator and 0 or 1))
            seed_prose(h)
            h:append_system_note(NOTE, { gap_above = true, tight_below = true })
            wait_for(function()
                return find_row(h, NOTE_TEXT) ~= nil
            end, "goal note")
            h:on_agent_start(ts)
            wait_for(function()
                return count_rows_with(h, "16:49") == 2
            end, "second assistant label")

            local lines = lines_of(h)
            local note_row = find_row(h, NOTE_TEXT)
            assert.is_not_nil(note_row)
            assert.are.equal("", lines[note_row - 1], "exactly one blank line above the note")
            assert.is_true(
                lines[note_row - 2] ~= nil and lines[note_row - 2] ~= "",
                "prior content sits two rows above"
            )
            assert.is_not_nil(lines[note_row + 1])
            assert.is_truthy(
                lines[note_row + 1]:find("16:49", 1, true),
                "assistant label sits immediately below the note"
            )
            assert.are.equal("", lines[note_row + 2], "one trailing blank after the assistant label")
        end)
    end

    it("is the only line on an empty history (no leading blank)", function()
        local h = new_history(1962)
        h:append_system_note(NOTE, { gap_above = true, tight_below = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note")
        assert.are.same({ NOTE_TEXT }, lines_of(h))
    end)

    it("does not add a second blank when the last line is already blank", function()
        local h = new_history(1963)
        h:append_system_note(NOTE, { gap_above = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note on empty history")
        assert.are.same({ NOTE_TEXT }, lines_of(h))

        local h2 = new_history(1964)
        h2:on_agent_start(ts)
        wait_for(function()
            return find_row(h2, "16:49") ~= nil
        end, "assistant label")
        h2:append_system_note(NOTE, { gap_above = true })
        wait_for(function()
            return find_row(h2, NOTE_TEXT) ~= nil
        end, "goal note after label")
        local lines = lines_of(h2)
        assert.are.equal(3, #lines, "label + one blank + note")
        assert.are.equal("", lines[2])
        assert.are.equal(NOTE_TEXT, lines[3])
    end)

    it("starts label-less streamed text directly below the note", function()
        local h = new_history(1966)
        seed_prose(h)
        h:append_system_note(NOTE, { gap_above = true, tight_below = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note")
        h:on_text_delta("fresh response")
        wait_for(function()
            return find_row(h, "fresh response") ~= nil
        end, "text rendered")

        local lines = lines_of(h)
        local note_row = find_row(h, NOTE_TEXT)
        local text_row = find_row(h, "fresh response")
        assert.are.equal(note_row + 1, text_row, "text starts directly below the note")
        assert.are.equal("fresh response", lines[text_row], "text is not concatenated onto the note row")
    end)

    it("glues a thinking block directly below the note and keeps its expand/collapse geometry", function()
        local h = new_history(1967)
        seed_prose(h)
        h:append_system_note(NOTE, { gap_above = true, tight_below = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note")
        h:on_thinking_start()
        wait_for(function()
            return find_row(h, "Thinking…") ~= nil
        end, "thinking header")

        local lines = lines_of(h)
        local note_row = find_row(h, NOTE_TEXT)
        local header_row = find_row(h, "Thinking…")
        assert.are.equal(note_row + 1, header_row, "thinking header starts directly below the note")
        assert.are.equal("", lines[header_row + 1], "thinking header keeps its trailing blank")

        h:on_thinking_delta("pondering")
        pump(100)
        h:on_thinking_end()
        wait_for(function()
            return find_row(h, "Thought for") ~= nil
        end, "thinking header frozen")
        local block = h._thinking_blocks[1]
        assert.is_not_nil(block)
        assert.is_false(block.leading_blank)
        h:set_blocks_expanded(true)
        pump()
        assert.is_not_nil(find_row(h, "pondering"), "expanded body shows the thinking text")
        h:set_blocks_expanded(false)
        pump()
        assert.is_not_nil(find_row(h, "Thought for"), "thinking header restored after collapse")
        h:set_blocks_expanded(true)
        pump()
        assert.is_not_nil(find_row(h, "pondering"), "thinking body intact after re-expand")
    end)

    it("glues the grouped assistant's first content row below the note", function()
        Config.options.assistant_render = saved.assistant_render
        Config.options.render = saved.render
        require("pi.ui.render")._reset()
        assert.are.equal("grouped", Config.options.assistant_render)

        local h = new_history(1968)
        seed_prose(h)
        h:append_system_note(NOTE, { gap_above = true, tight_below = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note")
        -- A second on_agent_start in grouped mode opens a label-less segment.
        h:on_agent_start(ts)
        pump()
        h:on_tool_start("bash", "g1", { command = "ls" })
        wait_for(function()
            return find_row(h, "1 step") ~= nil
        end, "grouped run summary")

        local lines = lines_of(h)
        local note_row = find_row(h, NOTE_TEXT)
        assert.is_not_nil(note_row)
        assert.are.equal("", lines[note_row - 1], "exactly one blank line above the note")
        assert.is_true(lines[note_row - 2] ~= nil and lines[note_row - 2] ~= "", "prior content sits two rows above")
        local first_content_row = note_row + 1
        assert.is_not_nil(lines[first_content_row])
        assert.is_truthy(
            lines[first_content_row]:find("1 step", 1, true),
            "grouped content row sits immediately below the note"
        )
        assert.are.equal("", lines[first_content_row + 1], "one trailing blank after the content block")
    end)

    it("clears the hint at a user message so the user block and next label keep normal spacing", function()
        Config.options.turn_separator = true
        local h = new_history(1965)
        seed_prose(h)
        h:append_system_note(NOTE, { gap_above = true, tight_below = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note")

        h:add_user_message("next request", ts)
        wait_for(function()
            return find_row(h, "next request") ~= nil
        end, "user message")

        local lines = lines_of(h)
        local note_row = find_row(h, NOTE_TEXT)
        -- Normal lead for a user message after content with turn_separator on = two blanks.
        assert.are.equal("", lines[note_row + 1], "first user lead blank")
        assert.are.equal("", lines[note_row + 2], "second user lead blank")
        assert.is_not_nil(lines[note_row + 3])
        assert.are_not.equal("", lines[note_row + 3], "user label follows the normal lead")

        h:on_agent_start(ts)
        wait_for(function()
            return count_rows_with(h, "16:49") == 2
        end, "second assistant label")
        local after = lines_of(h)
        local label_row = nil
        for i = #after, 1, -1 do
            if after[i]:find("16:49", 1, true) then
                label_row = i
                break
            end
        end
        assert.is_not_nil(label_row)
        -- Normal assistant spacing after a user body with turn_separator on: two blanks above, one trailing.
        assert.are.equal("", after[label_row - 1])
        assert.are.equal("", after[label_row - 2])
        assert.are_not.equal("", after[label_row - 3])
        assert.are.equal("", after[label_row + 1])
    end)

    -- The caption only tightens while it is still the last content row: a second
    -- note (which does not ask for tightening) pushes it away, so neither the
    -- user block nor the following label may inherit the glue. Nothing clears
    -- the caption explicitly -- the geometry check has to end it.
    it("stops tightening once later content pushes the caption away (second note, then a user turn)", function()
        Config.options.turn_separator = true
        local h = new_history(1969)
        seed_prose(h)
        h:append_system_note(NOTE, { gap_above = true, tight_below = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note")
        h:append_system_note({ { "◎ Goal · turn 2/2", "PiGoalMessageLabel" } }, { gap_above = true })
        wait_for(function()
            return find_row(h, "turn 2/2") ~= nil
        end, "second goal note")

        local lines = lines_of(h)
        local note_row = find_row(h, NOTE_TEXT)
        local second_row = find_row(h, "turn 2/2")
        assert.are.equal(note_row + 2, second_row, "second note keeps its own blank above")
        assert.are.equal("", lines[note_row + 1], "second note is not glued onto the first")

        h:add_user_message("next request", ts)
        wait_for(function()
            return find_row(h, "next request") ~= nil
        end, "user message")

        lines = lines_of(h)
        second_row = find_row(h, "turn 2/2")
        assert.are.equal("", lines[second_row + 1], "first user lead blank")
        assert.are.equal("", lines[second_row + 2], "second user lead blank")
        assert.is_not_nil(lines[second_row + 3])
        assert.are_not.equal("", lines[second_row + 3], "user block keeps its normal lead")

        h:on_agent_start(ts)
        wait_for(function()
            return count_rows_with(h, "16:49") == 2
        end, "second assistant label")
        lines = lines_of(h)
        local label_row = nil
        for i = #lines, 1, -1 do
            if lines[i]:find("16:49", 1, true) then
                label_row = i
                break
            end
        end
        assert.is_not_nil(label_row)
        assert.are.equal("", lines[label_row - 1], "assistant label keeps its first lead blank")
        assert.are.equal("", lines[label_row - 2], "assistant label keeps its second lead blank")
        assert.are_not.equal("", lines[label_row - 3], "user body sits above the lead")
    end)

    -- `History:clear()` resets the slot; the caption extmark dies with the
    -- buffer contents, so a rebuilt history can never glue to a dead caption.
    it("forgets the caption on History:clear so a rebuilt history is never tightened", function()
        Config.options.turn_separator = true
        local h = new_history(1970)
        seed_prose(h)
        h:append_system_note(NOTE, { gap_above = true, tight_below = true })
        wait_for(function()
            return find_row(h, NOTE_TEXT) ~= nil
        end, "goal note")
        h:clear()
        pump()
        assert.are.same({ "" }, lines_of(h), "clear leaves one empty row")

        -- Rebuild the same shape WITHOUT a tight note, then label a second turn.
        seed_prose(h)
        h:on_agent_start(ts)
        wait_for(function()
            return count_rows_with(h, "16:49") == 2
        end, "label after clear")

        local lines = lines_of(h)
        local label_row = nil
        for i = #lines, 1, -1 do
            if lines[i]:find("16:49", 1, true) then
                label_row = i
                break
            end
        end
        assert.is_not_nil(label_row)
        assert.are.equal("", lines[label_row - 1], "rebuilt label keeps its first lead blank")
        assert.are.equal("", lines[label_row - 2], "rebuilt label keeps its second lead blank")
        assert.are_not.equal("", lines[label_row - 3], "prose sits above the lead, nothing glued")
    end)
end)
