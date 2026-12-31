-- Parallel tool calls under the grouped (quiet) render.
--
-- Companion to tests/parallel_tools_render_spec.lua (classic flat geometry)
-- and tests/quiet_render_grouped_spec.lua (canonical sequential turn). These
-- fixtures pin the grouped-render × parallel-tool-call contract:
--
--   P0  bounded run geometry: trailing prose/user content stays byte-intact
--       when a late member event lands, and expanded member state survives a
--       run collapse/re-expand roundtrip.
--   P1  Q3 synthesized end (toolCallId never started) is grouped-aware: normal
--       tools join/open a run, breakers stay standalone.
--   P2  an abort closes affected runs deterministically, without a duration
--       token, with pinned/expanded rows in emission order and no duplicate
--       footers.
--   P3  a whitespace-only first text delta never seals an open run.
--   P4  two concurrent calls share one run in emission order, hidden runs drop
--       live updates, and replayed parallel calls derive duration from the
--       max end minus the first start.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local TAB = 1910
local BASE = 1750000000000

local function pump(ms)
    vim.wait(ms or 60, function()
        return false
    end)
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function text_of(h)
    return table.concat(lines_of(h), "\n")
end

--- Rows (0-indexed) whose text contains `sub` (plain match).
local function rows_with(h, sub)
    local out = {}
    for i, l in ipairs(lines_of(h)) do
        if l:find(sub, 1, true) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

--- First summary row (either fold glyph) containing `needle`.
local function summary_row_with(h, needle)
    for _, fold in ipairs({ Tools.GLYPHS.FOLD_CLOSE, Tools.GLYPHS.FOLD_OPEN }) do
        local rows = rows_with(h, fold .. needle)
        if rows[1] ~= nil then
            return rows[1]
        end
    end
    -- Expanded summary may be found via the header row of the run: fall back to _run_summary_row for runs[1]
    return nil
end

--- Rows starting with `prefix`.
local function count_prefix(h, prefix)
    local n = 0
    for _, l in ipairs(lines_of(h)) do
        if vim.startswith(l, prefix) then
            n = n + 1
        end
    end
    return n
end

local function header_rows(h, tool_name)
    local prefixes = {
        Tools.GLYPHS.FOLD_OPEN .. Tools.get_tool_icon(tool_name),
        Tools.GLYPHS.FOLD_CLOSE .. Tools.get_tool_icon(tool_name),
    }
    -- always_expanded renderers (todo_write etc.) use a plain indent prefix.
    local renderer = Tools.get_renderer(tool_name)
    if renderer and renderer.always_expanded then
        prefixes[#prefixes + 1] = Tools.GLYPHS.INDENT .. Tools.get_tool_icon(tool_name)
    end
    local out = {}
    for i, l in ipairs(lines_of(h)) do
        for _, open_prefix in ipairs(prefixes) do
            if vim.startswith(l, open_prefix) then
                out[#out + 1] = i - 1
                break
            end
        end
    end
    return out
end

--- Nearest fold-marked row above the one row containing `body_sub`.
local function header_row_above(h, body_sub)
    local rows = rows_with(h, body_sub)
    assert.are.equal(
        1,
        #rows,
        ("expected exactly one row containing %q, got %d:\n%s"):format(body_sub, #rows, table.concat(lines_of(h), "\n"))
    )
    local lines = lines_of(h)
    for r = rows[1] - 1, 0, -1 do
        local line = lines[r + 1] or ""
        if vim.startswith(line, Tools.GLYPHS.FOLD_OPEN) or vim.startswith(line, Tools.GLYPHS.FOLD_CLOSE) then
            return r
        end
    end
    error(("no fold-marked header above %q"):format(body_sub))
end

local function wait_for(pred, what)
    assert.is_true(vim.wait(10000, pred, 5), "timed out waiting for " .. what)
    pump(40)
end

local function open_window(h)
    local win = vim.api.nvim_open_win(h:buf(), false, {
        relative = "editor",
        row = 1,
        col = 1,
        width = 100,
        height = 40,
        style = "minimal",
    })
    h:set_win(win)
    pump(60)
    return win
end

local function txt(s)
    return { content = { { type = "text", text = s } } }
end

local function live(s)
    return { partialResult = { content = { { type = "text", text = s } } } }
end

describe("grouped render: parallel tool calls", function()
    local saved_flush_ms
    local created

    before_each(function()
        created = {}
        saved_flush_ms = History._stream_flush_ms
        History._stream_flush_ms = 1
        Config.options.render = { engine = "builtin" }
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        Config.options.assistant_render = "grouped"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    after_each(function()
        for _, h in ipairs(created) do
            local ok, win = pcall(function()
                return h:win()
            end)
            if ok and win and vim.api.nvim_win_is_valid(win) then
                pcall(vim.api.nvim_win_close, win, true)
            end
            pcall(function()
                h:clear()
            end)
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end
        History._stream_flush_ms = saved_flush_ms
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    ---@param tab integer
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        created[#created + 1] = h
        return h
    end

    --- Start the assistant turn and wait for its scheduled callback.
    local function start_turn(h)
        h:on_agent_start(nil)
        wait_for(function()
            return h._agent_start_time ~= nil
        end, "assistant turn start")
    end

    --- Start a bash tool and wait until its block belongs to a run.
    local function start_bash(h, id, command)
        h:on_tool_start("bash", id, { command = command })
        wait_for(function()
            local block = h._tool_blocks[id]
            return block ~= nil and block.run ~= nil
        end, "tool " .. id .. " started")
    end

    --- End a tool and wait until its block is marked finished.
    local function end_tool(h, name, id, result, is_error)
        h:on_tool_end(name, id, result, is_error)
        wait_for(function()
            local block = h._tool_blocks[id]
            return block ~= nil and block.finished == true
        end, "tool " .. id .. " finished")
    end

    describe("P0 trailing content geometry", function()
        it("keeps prose intact when a late end arrives on a collapsed run", function()
            local h = new_history(TAB)
            local win = open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")

            h:on_text_delta("prose after collapsed run")
            wait_for(function()
                return #rows_with(h, "prose after collapsed run") == 1
            end, "prose after the sealed run")

            local run = h._runs[1]
            assert.is_true(run.sealed, "prose seals the open run")
            assert.is_true(run.hidden, "the sealed run stays collapsed")

            end_tool(h, "bash", "a", txt("late failure output"), true)
            wait_for(function()
                return h._runs[1].failed == 1
            end, "late failure counted in the run")

            assert.are.equal(1, #h._runs, "late end does not open a second run")
            assert.are.equal(1, #rows_with(h, "prose after collapsed run"), "prose rendered exactly once")
            local summary_row = rows_with(h, "▸ bash")[1]
            assert.is_truthy(summary_row, "run summary still present:\n" .. text_of(h))
            assert.is_truthy(lines_of(h)[summary_row + 1]:find("1 failed", 1, true), "summary records the late failure")
            assert.is_true(
                #rows_with(h, Config.options.labels.tool_failure) >= 1,
                "late failure is pinned while collapsed"
            )
            assert.are.equal(1, #rows_with(h, "late failure output"), "pinned failure carries the late result")

            local collapsed = lines_of(h)
            vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run expands after the late end")
            assert.are.equal(1, #rows_with(h, "prose after collapsed run"), "prose survives expansion")
            assert.are.equal(1, #header_rows(h, "bash"), "member block restored once")
            -- The expanded failed block carries the output in its body; the
            -- grouped footer degrades to the classic status line (R7) because
            -- the body already shows the reason, so it appears once.
            assert.are.equal(
                1,
                #rows_with(h, "late failure output"),
                "member output present in body only; footer degraded"
            )
            assert.is_true(#rows_with(h, "error") >= 1, "degraded footer shows the status word")

            local new_summary_row = summary_row_with(h, "bash")
            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run collapses again")
            assert.are.same(collapsed, lines_of(h), "collapse restores the pinned view byte for byte")
            assert.are.equal(1, #rows_with(h, "prose after collapsed run"), "prose survives the collapse roundtrip")
        end)

        it("keeps prose intact when the run was expanded before the late end", function()
            local h = new_history(TAB + 1)
            local win = open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")

            local summary_row = rows_with(h, "▸ bash")[1]
            assert.is_truthy(summary_row, "summary row present")
            vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run starts expanded")

            h:on_text_delta("prose after expanded run")
            wait_for(function()
                return #rows_with(h, "prose after expanded run") == 1
            end, "prose after the expanded run")
            local run = h._runs[1]
            assert.is_true(run.sealed, "prose seals the expanded run")
            assert.is_true(run.expanded and not run.hidden, "expanded run stays visible when sealed")

            end_tool(h, "bash", "a", txt("late expanded failure"), true)
            wait_for(function()
                return h._runs[1].failed == 1
            end, "late failure counted in the expanded run")

            assert.are.equal(1, #h._runs, "late end does not open a second run")
            assert.are.equal(1, #rows_with(h, "prose after expanded run"), "prose rendered exactly once")
            assert.are.equal(1, #header_rows(h, "bash"), "member block stays rendered once")
            -- Body already shows the reason: footer degrades to classic status (R7).
            assert.are.equal(1, #rows_with(h, "late expanded failure"), "late output lands in body only")
            assert.is_true(#rows_with(h, "1 failed") >= 1, "expanded summary shows the late failure")
            local prose_row = rows_with(h, "prose after expanded run")[1]
            assert.is_true(prose_row > h:_run_summary_row(run), "prose stays below the run")

            vim.api.nvim_win_set_cursor(win, { summary_row_with(h, "bash") + 1, 0 })
            assert.is_true(h:toggle_run_block(), "expanded run collapses")
            assert.are.equal(1, #rows_with(h, "prose after expanded run"), "prose survives collapse")
            assert.is_true(#rows_with(h, Config.options.labels.tool_failure) >= 1, "late failure pinned after collapse")

            vim.api.nvim_win_set_cursor(win, { summary_row_with(h, "bash") + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run re-expands")
            assert.are.equal(1, #rows_with(h, "prose after expanded run"), "prose survives re-expand")
            assert.are.equal(
                1,
                #rows_with(h, "late expanded failure"),
                "expanded output survives roundtrip in body only"
            )
        end)

        it("keeps a user message after a sealed run intact when a late end arrives", function()
            local h = new_history(TAB + 2)
            open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")

            h:add_user_message("USER-BODY-42", os.time() * 1000, 0, nil)
            wait_for(function()
                return #rows_with(h, "USER-BODY-42") == 1
            end, "user message rendered")
            local run = h._runs[1]
            assert.is_true(run.sealed, "user message seals the open run")

            end_tool(h, "bash", "a", txt("late after user"), true)
            wait_for(function()
                return h._runs[1].failed == 1
            end, "late failure counted in sealed run")

            assert.are.equal(1, #h._runs, "late end does not open a second run")
            assert.are.equal(1, #rows_with(h, "USER-BODY-42"), "user content rendered exactly once")
            local summary_row = rows_with(h, "▸ bash")[1]
            assert.is_truthy(summary_row, "run summary present")
            assert.is_truthy(lines_of(h)[summary_row + 1]:find("1 failed", 1, true), "summary records the late failure")
            assert.are.equal(1, #rows_with(h, "late after user"), "late failure pinned")
        end)

        it("retains an expanded live update across collapse and re-expand", function()
            local h = new_history(TAB + 3)
            local win = open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")

            local summary_row = rows_with(h, "▸ bash")[1]
            vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run expands")
            local run = h._runs[1]
            assert.is_false(run.hidden, "run is visible")

            h:on_tool_update("bash", "a", live("live output line"))
            wait_for(function()
                return #rows_with(h, "live output line") == 1
            end, "live update rendered in the expanded run")
            local expanded_with_live = lines_of(h)

            local new_summary_row = summary_row_with(h, "bash")
            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run collapses")
            assert.are.equal(0, #rows_with(h, "live output line"), "collapsed pinned view hides live output")

            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run re-expands")
            assert.are.equal(1, #rows_with(h, "live output line"), "live update retained after re-expand")
            assert.are.same(expanded_with_live, lines_of(h), "expanded view restored byte for byte")
        end)

        it("keeps a member block's expansion state across a run roundtrip", function()
            local h = new_history(TAB + 4)
            local win = open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")
            start_bash(h, "b", "cmd-b")

            end_tool(h, "bash", "a", txt("a-out-1\na-out-2\na-out-3"), false)
            end_tool(h, "bash", "b", txt("b-out-1\nb-out-2\nb-out-3\nb-out-4"), false)

            local run = h._runs[1]
            local summary_row = rows_with(h, "▸ 2 bash")[1]
            assert.is_truthy(summary_row, "summary row present")
            vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run expands")
            -- Member blocks are materialized only when the run is expanded;
            -- the auto-collapse state is a property of that materialized view.
            local block_a = h._tool_blocks["a"]
            local block_b = h._tool_blocks["b"]
            assert.is_truthy(block_a and block_a.collapsed_inner_lines, "bash a auto-collapsed inside the run")
            assert.is_truthy(block_b and block_b.collapsed_inner_lines, "bash b auto-collapsed inside the run")
            assert.is_false(block_b.expanded, "bash b starts collapsed")
            local initial_expanded = lines_of(h)
            assert.are.equal(2, #header_rows(h, "bash"), "both member headers restored")

            -- Expand member b with its own <Tab>.
            local b_header = header_row_above(h, "cmd-b")
            vim.api.nvim_win_set_cursor(win, { b_header + 1, 0 })
            assert.is_true(h:toggle_tool_block(), "member b toggles on its own")
            assert.is_true(block_b.expanded, "member b expanded")
            assert.are.equal(1, #rows_with(h, "b-out-4"), "member b's full output is visible")

            -- Run collapse -> re-expand keeps b expanded.
            local new_summary_row = summary_row_with(h, "2 bash")
            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run collapses")
            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run re-expands")
            assert.is_true(block_b.expanded, "member b stays expanded after the run roundtrip")
            assert.are.equal(1, #rows_with(h, "b-out-4"), "buffer still shows b expanded")

            -- Collapse member b, then the run roundtrip shows b collapsed again.
            local b_header_again = header_row_above(h, "cmd-b")
            vim.api.nvim_win_set_cursor(win, { b_header_again + 1, 0 })
            assert.is_true(h:toggle_tool_block(), "member b collapses again")
            assert.is_false(block_b.expanded, "member b collapsed")
            local summary_row_again = summary_row_with(h, "2 bash")
            vim.api.nvim_win_set_cursor(win, { summary_row_again + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run collapses after b")
            vim.api.nvim_win_set_cursor(win, { summary_row_again + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run re-expands after b")
            assert.is_false(block_b.expanded, "member b stays collapsed after the run roundtrip")
            assert.are.same(initial_expanded, lines_of(h), "member b's collapsed view restored byte for byte")

            assert.are.equal(run, block_b.run, "b still belongs to the same run")
        end)
    end)

    describe("P1 Q3 synthesized tool ends", function()
        it("folds a ghost end into a new run when no run is open", function()
            local h = new_history(TAB + 10)
            open_window(h)

            h:on_tool_end("bash", "ghost", txt("synthesized output"), false)
            wait_for(function()
                local block = h._tool_blocks["ghost"]
                return block ~= nil and block.finished == true
            end, "synthesized ghost end")

            assert.are.equal(1, #h._runs, "a ghost end opens one run")
            local run = h._runs[1]
            assert.are.equal(1, run.steps, "synthesized tool counted as one step")
            assert.are.same({ "bash" }, run.tool_names, "synthesized tool counted in the breakdown")
            assert.is_truthy(text_of(h):find("▸ bash", 1, true), "summary shows the synthesized tool")

            assert.are.equal(0, #header_rows(h, "bash"), "no standalone block while collapsed")
            assert.are.equal(0, #rows_with(h, "synthesized output"), "no standalone output while collapsed")

            assert.is_true(h:_run_set_expanded(run, true), "run expands")
            assert.are.equal(1, #header_rows(h, "bash"), "expanded run contains the synthesized block once")
            local output_rows = rows_with(h, "synthesized output")
            assert.are.equal(1, #output_rows, "synthesized output rendered once inside the block")
            assert.is_true(output_rows[1] > header_rows(h, "bash")[1], "output sits below its own header")
        end)

        it("joins an open run and updates its counts and failure pins", function()
            local h = new_history(TAB + 11)
            open_window(h)
            start_bash(h, "a", "cmd-a")
            assert.are.equal(1, #h._runs, "first tool opens one run")

            h:on_tool_end("bash", "ghost", txt("ghost boom"), true)
            wait_for(function()
                local block = h._tool_blocks["ghost"]
                return block ~= nil and block.finished == true and h._runs[1].failed == 1
            end, "ghost end joined the open run")

            assert.are.equal(1, #h._runs, "ghost end does not open a second run")
            local run = h._runs[1]
            assert.are.equal(2, run.steps, "both tools counted in the run")
            assert.are.same({ "bash", "bash" }, run.tool_names, "both tool names recorded")
            assert.are.equal(1, run.failed, "ghost failure counted")
            local summary = lines_of(h)[h:_run_summary_row(run) + 1]
            assert.is_truthy(summary:find("▸ 2 bash", 1, true), "summary counts both calls")
            assert.is_truthy(summary:find("1 failed", 1, true), "summary records the ghost failure")
            assert.are.equal(1, #rows_with(h, Config.options.labels.tool_failure), "ghost failure pinned")
            assert.is_true(#rows_with(h, "ghost boom") >= 1, "pinned failure carries the ghost result")

            assert.is_true(h:_run_set_expanded(run, true), "run expands")
            assert.are.equal(2, #header_rows(h, "bash"), "both member blocks restored")
            -- Body already shows the reason: footer degrades to classic status (R7).
            assert.are.equal(1, #rows_with(h, "ghost boom"), "ghost output visible in body only")

            -- The still-running first tool ends after the ghost: same run, no
            -- duplicate block or footer.
            end_tool(h, "bash", "a", txt("a done"), false)
            assert.are.equal(1, #h._runs, "ending the first tool keeps one run")
            assert.are.equal(2, h._runs[1].steps, "step count unchanged")
            assert.are.equal(2, #header_rows(h, "bash"), "expanded view shows both blocks only once")
            assert.are.equal(1, #rows_with(h, "a done"), "first tool's output lands in its block")
        end)

        it("opens a new run after prose following a sealed run", function()
            local h = new_history(TAB + 12)
            open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")
            end_tool(h, "bash", "a", txt("a output"), false)

            h:on_text_delta("prose between runs")
            wait_for(function()
                return #rows_with(h, "prose between runs") == 1
            end, "prose sealed the first run")
            assert.are.equal(1, #h._runs, "first run only")
            assert.is_true(h._runs[1].sealed, "first run sealed by prose")

            h:on_tool_end("bash", "ghost", txt("ghost after prose"), false)
            wait_for(function()
                local block = h._tool_blocks["ghost"]
                return block ~= nil and block.finished == true and #h._runs == 2
            end, "ghost opened a second run")

            local r1, r2 = h._runs[1], h._runs[2]
            assert.is_true(r1.sealed, "first run stays sealed")
            assert.are.equal(1, r2.steps, "ghost counted in the new run")
            assert.are.equal(1, #rows_with(h, "prose between runs"), "prose rendered exactly once")

            local r1_row = h:_run_summary_row(r1)
            local prose_row = rows_with(h, "prose between runs")[1]
            local r2_row = h:_run_summary_row(r2)
            assert.is_truthy(r1_row and r2_row, "both run summaries present")
            assert.is_true(r1_row < prose_row, "prose stays below the sealed run")
            assert.is_true(prose_row < r2_row, "ghost opens its run after the prose")

            assert.is_true(h:_run_set_expanded(r2, true), "second run expands")
            assert.are.equal(1, #rows_with(h, "ghost after prose"), "ghost output in the second run")
            assert.are.equal(1, #rows_with(h, "prose between runs"), "prose unaffected by expanding the second run")
        end)

        it("renders an unknown breaker end standalone and does not count it as a member", function()
            local h = new_history(TAB + 13)
            open_window(h)
            start_bash(h, "a", "cmd-a")
            local run = h._runs[1]
            assert.are.equal(1, run.steps, "open run has one member")

            h:on_tool_end("todo_write", "todo-ghost", txt("todo ghost text"), false)
            wait_for(function()
                local block = h._tool_blocks["todo-ghost"]
                return block ~= nil and block.finished == true
            end, "breaker ghost end")

            assert.are.equal(1, #h._runs, "breaker does not open another run")
            assert.is_true(run.sealed, "breaker seals the open run")
            assert.are.equal(1, run.steps, "breaker is not counted as a run step")
            assert.are.same({ "bash" }, run.tool_names, "breaker is not in the run breakdown")
            assert.are.equal(1, #run.members, "breaker is not a run member")
            assert.are.equal(1, #header_rows(h, "todo_write"), "breaker renders standalone")
            assert.are.equal(1, #rows_with(h, "todo ghost text"), "breaker output is visible while runs are collapsed")
            assert.is_truthy(
                not lines_of(h)[h:_run_summary_row(run) + 1]:find("todo", 1, true),
                "run summary does not mention the breaker"
            )
        end)

        it("joins an open run for an unknown inline tool end", function()
            local h = new_history(TAB + 14)
            open_window(h)
            start_bash(h, "a", "cmd-a")
            local run = h._runs[1]

            h:on_tool_end("read", "ghost-read", txt("line one\nline two"), false)
            wait_for(function()
                local block = h._tool_blocks["ghost-read"]
                return block ~= nil and block.finished == true
            end, "inline ghost end")

            assert.are.equal(1, #h._runs, "inline ghost joins the open run")
            assert.are.equal(2, run.steps, "inline tool counted as a step")
            assert.are.same({ "bash", "read" }, run.tool_names, "inline tool counted in breakdown")
            local summary = lines_of(h)[h:_run_summary_row(run) + 1]
            assert.is_truthy(summary:find("▸ bash, read", 1, true), "summary lists the inline tool")

            local inline_prefix = Tools.GLYPHS.INDENT .. Tools.get_tool_icon("read")
            assert.are.equal(0, count_prefix(h, inline_prefix), "inline row hidden while run collapsed")
            assert.is_true(h:_run_set_expanded(run, true), "run expands")
            assert.are.equal(1, count_prefix(h, inline_prefix), "inline row restored once inside the run")
            assert.are.equal(1, #header_rows(h, "bash"), "bash member block still present")
        end)
    end)

    describe("P2 abort determinism", function()
        --- Run the concurrent-start abort fixture and wait for both closures.
        ---@param tab integer
        ---@return pi.ChatHistory
        local function abort_fixture(tab)
            local h = new_history(tab)
            open_window(h)
            start_bash(h, "a", "cmd-a")
            start_bash(h, "b", "cmd-b")
            assert.are.equal(1, #h._runs, "both concurrent calls share one run")
            -- Let wall time advance so an un-aborted summary would carry a duration.
            pump(80)

            h:mark_pending_tools_errored("aborted")
            wait_for(function()
                local a, b = h._tool_blocks["a"], h._tool_blocks["b"]
                return a ~= nil and b ~= nil and a.finished == true and b.finished == true and h._runs[1].failed == 2
            end, "both aborted blocks closed")
            wait_for(function()
                return #rows_with(h, Config.options.labels.tool_failure) == 2
            end, "both failure pins rendered")
            return h
        end

        it("renders byte-identical aborted runs with an explicit aborted marker and no duration token", function()
            local h1 = abort_fixture(TAB + 20)
            local h2 = abort_fixture(TAB + 21)
            assert.are.same(lines_of(h1), lines_of(h2), "aborted grouped rendering is deterministic")

            local run = h1._runs[1]
            assert.is_true(run.aborted, "affected run marked aborted")
            assert.are.equal(0, run.elapsed_ms, "aborted run keeps zero elapsed time")
            local summary = lines_of(h1)[h1:_run_summary_row(run) + 1]
            local expected = Tools.GLYPHS.FOLD_CLOSE .. "2 bash · aborted · 2 failed"
            assert.are.equal(expected, summary, "aborted summary omits duration")
            assert.is_nil(summary:find("%d+ms"), "no ms duration token in the aborted summary")
            assert.is_nil(summary:find("%d+s"), "no seconds duration token in the aborted summary")
            assert.is_truthy(summary:find("2 failed", 1, true), "aborted summary records both failures")

            -- Pinned failure rows keep emission order (a then b).
            local failure_rows = rows_with(h1, Config.options.labels.tool_failure)
            assert.are.equal(2, #failure_rows, "one pinned failure row per aborted call")
            local pinned_a = rows_with(h1, "cmd-a")
            local pinned_b = rows_with(h1, "cmd-b")
            assert.are.equal(1, #pinned_a, "emitted-first call appears once in the pinned view")
            assert.are.equal(1, #pinned_b, "emitted-second call appears once in the pinned view")
            assert.is_true(pinned_a[1] < pinned_b[1], "pinned failure rows follow emission order")

            -- Expanded member blocks follow emission order with one footer each.
            assert.is_true(h1:_run_set_expanded(run, true), "aborted run expands")
            local headers = header_rows(h1, "bash")
            assert.are.equal(2, #headers, "both aborted member blocks restored")
            local cmd_a = rows_with(h1, "cmd-a")
            local cmd_b = rows_with(h1, "cmd-b")
            assert.are.equal(1, #cmd_a, "first member block appears once")
            assert.are.equal(1, #cmd_b, "second member block appears once")
            assert.is_true(cmd_a[1] > headers[1] and cmd_a[1] < headers[2], "first member sits in the first block")
            assert.is_true(cmd_b[1] > headers[2], "second member sits in the second block")

            local expanded_footers = rows_with(h1, Config.options.labels.tool_failure)
            assert.are.equal(2, #expanded_footers, "exactly one failure footer per aborted block")
            -- Each expanded block carries the abort message once in its body
            -- (footer degraded to classic status, R7); the run summary row
            -- adds one more `aborted` marker.
            assert.are.equal(
                3,
                #rows_with(h1, "aborted"),
                "each block carries the abort message in body only, plus the summary marker"
            )
            assert.is_true(expanded_footers[1] < headers[2], "first footer belongs to the first block")
            assert.is_true(expanded_footers[2] > headers[2], "second footer belongs to the second block")

            -- The expanded rendering is deterministic too.
            assert.is_true(h2:_run_set_expanded(h2._runs[1], true), "second aborted run expands")
            assert.are.same(lines_of(h1), lines_of(h2), "expanded aborted rendering is deterministic")
        end)
    end)

    describe("P3 whitespace-only first delta", function()
        it("does not seal an open run on a newline-only first delta", function()
            local h = new_history(TAB + 30)
            open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")
            local run = h._runs[1]
            assert.are.equal(1, #h._runs, "first tool opened one run")
            assert.is_true(h._first_delta, "first delta still pending")

            h:on_text_delta("\n")
            wait_for(function()
                return h._first_delta == false
            end, "newline-only first delta processed")
            assert.are.equal(1, #h._runs, "newline-only delta does not seal the run")
            assert.is_false(run.sealed, "run stays open after the empty delta")
            assert.are.equal(run, h._run, "run remains the current open run")

            start_bash(h, "b", "cmd-b")
            assert.are.equal(1, #h._runs, "second tool joins the same run")
            assert.are.equal(2, run.steps, "both tools counted in the open run")
            assert.are.same({ "bash", "bash" }, run.tool_names, "second tool appended to breakdown")
            assert.is_false(run.sealed, "run still open after the second tool")

            h:on_text_delta("real prose seals the run")
            wait_for(function()
                return #rows_with(h, "real prose seals the run") == 1
            end, "real prose rendered")
            assert.is_true(run.sealed, "real prose seals the run")
            assert.is_nil(h._run, "no run stays open after prose")
            assert.are.equal(1, #h._runs, "prose did not open another run")
        end)
    end)

    describe("P4 grouped parallel coverage", function()
        it("keeps concurrent calls in one run in emission order across hidden updates and ends", function()
            local h = new_history(TAB + 40)
            local win = open_window(h)
            start_turn(h)
            start_bash(h, "a", "cmd-a")
            start_bash(h, "b", "cmd-b")

            assert.are.equal(1, #h._runs, "two concurrent starts share one run")
            local run = h._runs[1]
            assert.are.equal(2, run.steps, "both calls counted")
            assert.are.same({ "bash", "bash" }, run.tool_names, "tool names in emission order")
            assert.are.equal(2, #run.members, "two member records")
            assert.are.equal("cmd-a", run.members[1].input.command, "first member is a")
            assert.are.equal("cmd-b", run.members[2].input.command, "second member is b")
            local summary = lines_of(h)[h:_run_summary_row(run) + 1]
            assert.is_truthy(summary:find("▸ 2 bash", 1, true), "summary shows both bash calls")
            assert.are.equal(0, #header_rows(h, "bash"), "no member headers while collapsed")

            -- Hidden run drops live updates entirely.
            local collapsed_running = lines_of(h)
            h:on_tool_update("bash", "a", live("live-a"))
            h:on_tool_update("bash", "b", live("live-b"))
            pump(120)
            assert.are.same(collapsed_running, lines_of(h), "hidden run never takes a live update")

            -- Out-of-order completion: b ends before a.
            end_tool(h, "bash", "b", txt("res-b"), false)
            end_tool(h, "bash", "a", txt("res-a"), false)
            local collapsed_after = lines_of(h)
            assert.are.equal(0, #rows_with(h, "live-a"), "live update a discarded")
            assert.are.equal(0, #rows_with(h, "live-b"), "live update b discarded")

            local summary_row = h:_run_summary_row(run)
            assert.is_truthy(summary_row, "summary row present")
            vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run expands")
            local expanded = lines_of(h)
            local headers = header_rows(h, "bash")
            assert.are.equal(2, #headers, "both blocks restored")
            local res_a = rows_with(h, "res-a")
            local res_b = rows_with(h, "res-b")
            assert.are.equal(1, #res_a, "a's final result rendered once")
            assert.are.equal(1, #res_b, "b's final result rendered once")
            assert.is_true(res_a[1] > headers[1] and res_a[1] < headers[2], "a's result stays inside a's block")
            assert.is_true(res_b[1] > headers[2], "b's result stays inside b's block")
            assert.is_true(headers[1] < headers[2], "blocks keep emission order despite reversed ends")

            -- Expand/collapse roundtrip is byte-for-byte lossless.
            local new_summary_row = h:_run_summary_row(run)
            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run collapses")
            assert.are.same(collapsed_after, lines_of(h), "collapse restores the summary view byte for byte")
            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run re-expands")
            assert.are.same(expanded, lines_of(h), "re-expand restores the member view byte for byte")
            vim.api.nvim_win_set_cursor(win, { new_summary_row + 1, 0 })
            assert.is_true(h:toggle_run_block(), "run collapses for copy/set_blocks checks")

            local target = h:copy_target_at(h:_run_summary_row(run))
            assert.is_truthy(target, "summary row has a copy target")
            assert.are.equal("run", target.kind, "copy target is the whole run")
            assert.is_truthy(target.text:find("cmd-a", 1, true), "copy includes the first command")
            assert.is_truthy(target.text:find("cmd-b", 1, true), "copy includes the second command")

            local collapsed_final = lines_of(h)
            assert.is_true(h:set_blocks_expanded(true), "global expand changes state")
            assert.is_true(run.expanded, "run follows the global expand")
            assert.is_true(#lines_of(h) > #collapsed_final, "global expand shows member content")
            assert.is_true(h:set_blocks_expanded(false), "global collapse changes state")
            assert.is_false(run.expanded, "run follows the global collapse")
            assert.are.same(collapsed_final, lines_of(h), "global roundtrip restores the summary view byte for byte")
        end)

        it("derives replayed parallel duration from max end minus first start and pins failures", function()
            local h = new_history(TAB + 41)
            open_window(h)
            h._replaying = true
            h:add_user_message("Run both checks.", BASE - 5000, 0, nil)
            h:on_agent_start(BASE)
            h:on_tool_start("bash", "bash-1", { command = "cmd-one" }, { replay = true, started_at = BASE })
            h:on_tool_start("bash", "bash-2", { command = "cmd-two" }, { replay = true, started_at = BASE })
            -- Completion order and timestamp order are both reversed relative
            -- to emission: bash-2 reports the latest end timestamp first.
            h:on_tool_end("bash", "bash-2", txt("ok two"), false, { replay = true, ended_at = BASE + 35400 })
            h:on_tool_end("bash", "bash-1", txt("boom one"), true, { replay = true, ended_at = BASE + 12000 })
            h:on_agent_end()
            h._replaying = false

            wait_for(function()
                local a, b = h._tool_blocks["bash-1"], h._tool_blocks["bash-2"]
                return a ~= nil and b ~= nil and a.finished == true and b.finished == true and #h._runs == 1
            end, "replayed parallel tools finished")
            pump(120)

            assert.are.equal(1, #h._runs, "parallel replayed calls form one run")
            local run = h._runs[1]
            assert.are.equal(2, run.steps, "both replayed tools counted")
            assert.are.same({ "bash", "bash" }, run.tool_names, "both replayed tool names recorded")
            assert.are.equal(1, run.failed, "replayed failure counted")
            assert.are.equal(BASE, run.start_ms, "first start is the earliest assistant timestamp")
            assert.are.equal(BASE + 35400, run.end_ms, "max toolResult timestamp wins")
            assert.are.equal(35400, run.elapsed_ms, "duration is max end minus first start")
            local summary = lines_of(h)[h:_run_summary_row(run) + 1]
            local expected = Tools.GLYPHS.FOLD_CLOSE .. "2 bash · 35.4s · 1 failed"
            assert.are.equal(expected, summary, "replayed run summary carries derived duration and failure")

            local failures = rows_with(h, Config.options.labels.tool_failure)
            assert.are.equal(1, #failures, "failed replay call is pinned")
            assert.is_true(#rows_with(h, "boom one") >= 1, "pinned failure carries the replay result")
            assert.is_true(#rows_with(h, "cmd-one") >= 1, "pinned failure names the failed command")

            assert.is_true(h:_run_set_expanded(run, true), "replayed run expands")
            local headers = header_rows(h, "bash")
            assert.are.equal(2, #headers, "both replayed member blocks restored")
            local cmd_one = rows_with(h, "cmd-one")
            local cmd_two = rows_with(h, "cmd-two")
            assert.are.equal(1, #cmd_one, "first replayed command appears once")
            assert.are.equal(1, #cmd_two, "second replayed command appears once")
            assert.is_true(
                cmd_one[1] > headers[1] and cmd_one[1] < headers[2],
                "first command stays in the first block"
            )
            assert.is_true(cmd_two[1] > headers[2], "second command stays in the second block")
            local boom = rows_with(h, "boom one")
            local ok_two = rows_with(h, "ok two")
            assert.is_true(#boom >= 1 and #ok_two >= 1, "both replayed results rendered")
            assert.is_true(boom[1] < headers[2], "failed result stays inside the first block")
            assert.is_true(ok_two[1] > headers[2], "successful result stays inside the second block")
        end)
    end)
end)
