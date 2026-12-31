-- Goal panel (:PiGoal) and Goal form (`/goal edit`) UI — lua/pi/ui/goal.lua.
--
-- Hermetic: session resolver, pi.goal and the shared input dialog are stubbed
-- (no RPC, no real session manager, no real float), config is assigned directly
-- (no runtime publish), and the panel window width is mocked wide so row
-- assertions are not truncated.
--
-- The form is driven through its real buffer-local keymaps (`j`/`k`/`<CR>`/`s`/
-- `q`/`<Esc>`), exactly like the Loop Builder's tests/loop_form_spec.lua.

local Config = require("pi.config")
local Sidebar = require("pi.ui.sidebar")
local Workspace = require("pi.ui.workspace")

local saved_manager = package.loaded["pi.sessions.manager"]
local saved_goal = package.loaded["pi.goal"]
local saved_notify = package.loaded["pi.notify"]
local original_goal_config = Config.options.goal

local sessions_by_tab = {}
local goals_by_session = {}
local sent_commands = {}
local send_result = true
local notify_log = {}
local manager_stub = {
    get = function()
        return sessions_by_tab[vim.api.nvim_get_current_tabpage()]
    end,
    get_for_tab = function(tab)
        return sessions_by_tab[tab]
    end,
}
local goal_stub = {
    get = function(session)
        return goals_by_session[session]
    end,
    send_command = function(session, text)
        sent_commands[#sent_commands + 1] = { session = session, text = text }
        return send_result
    end,
}

package.loaded["pi.sessions.manager"] = manager_stub
package.loaded["pi.goal"] = goal_stub
package.loaded["pi.notify"] = {
    info = function(msg)
        notify_log[#notify_log + 1] = { kind = "info", message = msg }
    end,
    warn = function(msg)
        notify_log[#notify_log + 1] = { kind = "warn", message = msg }
    end,
    error = function(msg)
        notify_log[#notify_log + 1] = { kind = "error", message = msg }
    end,
}

local Panel = require("pi.ui.goal")

local function current_tab()
    return vim.api.nvim_get_current_tabpage()
end

local function new_session(id)
    return { id = id or "sess-goal" }
end

local function make_goal(overrides)
    local goal = {
        v = 1,
        id = "goal0001",
        objective = "make tests pass",
        done_when = "exit 0",
        verify = "make test",
        max_turns = 10,
        turns_used = 3,
        max_tokens = 2000000,
        max_cost = 5,
        max_wall_ms = 7200000,
        no_progress_streak = 0,
        evaluator_failures = 0,
        status = "paused",
        paused_reason = "no_progress",
        created_at = 1000,
        updated_at = 2000,
        evaluator_usage = { input_tokens = 1200, output_tokens = 345, cost = 0.0123 },
        turn_usage = {
            input_tokens = 1000000,
            output_tokens = 200000,
            cache_read = 0,
            cache_write = 0,
            total_tokens = 1200000,
            cost = 0.42,
        },
        wall_ms_used = 720000,
        last_active_at = 0,
        last_verdict = {
            turn = 3,
            verdict = "continue",
            reason = "still failing",
            evidence = { "a.lua:1", "b.lua:2" },
            progress = false,
            next_step = "fix b",
        },
        history = {
            { turn = 2, verdict = "continue", reason = "second", evidence = {}, progress = true },
            { turn = 3, verdict = "continue", reason = "third", evidence = {}, progress = false },
        },
    }
    if overrides then
        for k, v in pairs(overrides) do
            goal[k] = v
        end
    end
    if goal.status ~= "paused" then
        goal.paused_reason = nil
    end
    return goal
end

local function press(key, count)
    for _ = 1, count or 1 do
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "x", false)
    end
end

---@param win integer
---@return string
local function title_text(win)
    local config = vim.api.nvim_win_get_config(win)
    if type(config.title) == "string" then
        return config.title
    end
    local parts = {}
    for _, chunk in ipairs(config.title or {}) do
        parts[#parts + 1] = chunk[1]
    end
    return table.concat(parts)
end

local function panel_win()
    return Panel.win(current_tab())
end

local function panel_buf()
    local win = panel_win()
    return win and vim.api.nvim_win_get_buf(win) or nil
end

local function panel_lines()
    local b = panel_buf()
    if not b then
        return {}
    end
    return vim.api.nvim_buf_get_lines(b, 0, -1, false)
end

local function panel_text()
    return table.concat(panel_lines(), "\n")
end

local function row_lines()
    local out = {}
    for _, row in ipairs(Panel._rows()) do
        out[#out + 1] = row.line
    end
    return out
end

local function hls_on_line(buf, lnum)
    local groups = {}
    for _, mark in
        ipairs(vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("pi-goal-panel"), { lnum - 1, 0 }, {
            lnum - 1,
            -1,
        }, { details = true }))
    do
        local hl = mark[4] and mark[4].hl_group
        if hl then
            groups[hl] = true
        end
    end
    return groups
end

local function wait_for(pred, msg)
    assert.is_true(vim.wait(2000, pred, 5), msg or "condition not met")
end

local function wait_settle()
    vim.wait(120, function()
        return false
    end, 5)
end

local function last_warn()
    for i = #notify_log, 1, -1 do
        if notify_log[i].kind == "warn" then
            return notify_log[i].message
        end
    end
    return nil
end

local function decode_base64url(encoded)
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    local map = {}
    for i = 1, #alphabet do
        map[alphabet:sub(i, i)] = i - 1
    end
    encoded = encoded:gsub("=+$", "")
    local out = {}
    local i = 1
    while i <= #encoded do
        local c1 = map[encoded:sub(i, i)]
        local c2 = map[encoded:sub(i + 1, i + 1)]
        local c3 = map[encoded:sub(i + 2, i + 2)]
        local c4 = map[encoded:sub(i + 3, i + 3)]
        local n = c1 * 262144 + c2 * 4096 + (c3 or 0) * 64 + (c4 or 0)
        out[#out + 1] = string.char(math.floor(n / 65536) % 256)
        if c3 then
            out[#out + 1] = string.char(math.floor(n / 256) % 256)
        end
        if c4 then
            out[#out + 1] = string.char(n % 256)
        end
        i = i + 4
    end
    return table.concat(out)
end

describe("goal panel", function()
    local original_confirm = vim.fn.confirm
    local original_win_get_width = vim.api.nvim_win_get_width
    local original_notify = vim.notify
    local original_set_lines = vim.api.nvim_buf_set_lines
    local test_panel_width = 120
    ---@type pi.TabId
    local tab
    ---@type table
    local session

    before_each(function()
        Panel._reset()
        Sidebar._reset()
        pcall(Workspace._reset)
        Config.options.goal = {
            default_turns = 100,
            no_progress_limit = 3,
            panel = {
                position = "right",
                width = 60,
                height = 0.4,
                order = 2,
                auto_open = false,
                open_with_chat = false,
            },
        }
        sessions_by_tab = {}
        goals_by_session = {}
        sent_commands = {}
        send_result = true
        notify_log = {}
        vim.fn.confirm = original_confirm
        vim.notify = original_notify
        vim.api.nvim_buf_set_lines = original_set_lines
        test_panel_width = 120
        vim.api.nvim_win_get_width = function(win)
            local ok, b = pcall(vim.api.nvim_win_get_buf, win)
            if ok and test_panel_width and vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "pi-goal" then
                return test_panel_width
            end
            return original_win_get_width(win)
        end

        tab = current_tab()
        session = new_session("sess-goal")
        sessions_by_tab[tab] = session
        Panel._set_session_resolver(function(target)
            return sessions_by_tab[target]
        end)
    end)

    after_each(function()
        Panel._reset()
        Sidebar._reset()
        pcall(Workspace._reset)
        vim.fn.confirm = original_confirm
        vim.notify = original_notify
        vim.api.nvim_buf_set_lines = original_set_lines
        vim.api.nvim_win_get_width = original_win_get_width
        Config.options.goal = original_goal_config
        package.loaded["pi.sessions.manager"] = saved_manager
        package.loaded["pi.goal"] = saved_goal
        package.loaded["pi.notify"] = saved_notify
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_is_valid(win) then
                local b = vim.api.nvim_win_get_buf(win)
                local ft = vim.bo[b].filetype
                if ft == "pi-goal" or ft == "pi-goal-form" or ft == "pi-dialog" then
                    pcall(vim.api.nvim_win_close, win, true)
                end
            end
        end
        while vim.fn.tabpagenr("$") > 1 do
            local count = vim.fn.tabpagenr("$")
            pcall(vim.cmd, "tabclose")
            if vim.fn.tabpagenr("$") >= count then
                break
            end
        end
        -- Re-install the stubs for the next test's before_each.
        package.loaded["pi.sessions.manager"] = manager_stub
        package.loaded["pi.goal"] = goal_stub
        package.loaded["pi.notify"] = {
            info = function(msg)
                notify_log[#notify_log + 1] = { kind = "info", message = msg }
            end,
            warn = function(msg)
                notify_log[#notify_log + 1] = { kind = "warn", message = msg }
            end,
            error = function(msg)
                notify_log[#notify_log + 1] = { kind = "error", message = msg }
            end,
        }
    end)

    describe("windows", function()
        it("opens a read-only shared goal buffer in a side window and closes/toggles it", function()
            assert.is_nil(Panel.win(tab))
            local win = Panel.open()
            assert.is_not_nil(win)
            assert.is_true(vim.api.nvim_win_is_valid(win))
            assert.are.equal(win, Panel.win(tab))
            assert.are.equal(win, vim.api.nvim_get_current_win())
            local b = vim.api.nvim_win_get_buf(win)
            assert.are.equal("pi://goal", vim.api.nvim_buf_get_name(b))
            assert.are.equal("pi-goal", vim.bo[b].filetype)
            assert.are.equal("nofile", vim.bo[b].buftype)
            assert.is_false(vim.bo[b].modifiable)
            assert.is_false(vim.bo[b].swapfile)
            assert.is_false(vim.bo[b].buflisted)
            assert.are.equal(-1, vim.bo[b].undolevels)
            assert.are.equal(3, Panel._header_lines())

            Panel.toggle()
            assert.is_nil(Panel.win(tab))
            assert.is_false(vim.api.nvim_win_is_valid(win))

            Panel.toggle()
            assert.is_not_nil(Panel.win(tab))
            Panel.close()
            assert.is_nil(Panel.win(tab))
        end)

        it("closes only the matching session's panel via close_for_session", function()
            local other = new_session("sess-other")
            Panel.open()
            local win = assert(Panel.win(tab))
            Panel.close_for_session(other)
            assert.are.equal(win, Panel.win(tab), "another session must not close this panel")
            Panel.close_for_session(session)
            assert.is_nil(Panel.win(tab))
            assert.is_false(vim.api.nvim_win_is_valid(win))
            Panel.close_tab(999999)
        end)

        it("shares one buffer across tabs with separate windows", function()
            Panel.open()
            local win_a = assert(Panel.win(tab))
            local buf_a = vim.api.nvim_win_get_buf(win_a)

            vim.cmd("tabnew")
            local tab_b = current_tab()
            sessions_by_tab[tab_b] = new_session("sess-tab-b")
            Panel.open()
            local win_b = assert(Panel.win(tab_b))
            assert.are_not.equal(win_a, win_b)
            assert.are.equal(buf_a, vim.api.nvim_win_get_buf(win_b))

            Panel.close_tab(tab)
            assert.is_nil(Panel.win(tab))
            assert.are_not.equal(tab, current_tab(), "closing a background tab keeps the current tab")
            assert.are.equal(win_b, Panel.win(tab_b))
        end)
    end)

    describe("rendering", function()
        it("renders status, fields, verdict, usage and history newest first with highlights", function()
            goals_by_session[session] = make_goal()
            Panel.open()
            local expected = {
                "Status: paused (no_progress)",
                "Objective: make tests pass",
                "Done when: exit 0",
                "Verify command: make test",
                "Budget: turns 3/10 · tokens 1.2M/2.0M · cost $0.42/$5.00 · wall 12m/2h",
                "Usage: 1.2M tok · $0.42 · 12m · (evaluator 1.5k tok · $0.01)",
                "",
                "Latest verdict: #3 continue",
                "  reason: still failing",
                "  evidence: a.lua:1",
                "  evidence: b.lua:2",
                "  next step: fix b",
                "  progress: no",
                "",
                "History: 2 entries · newest first",
                "  #3 continue — third",
                "  #2 continue — second",
            }
            assert.are.same(expected, row_lines())
            local rows = Panel._rows()
            assert.are.equal("PiGoalSection", rows[1].chunks[1][3])
            assert.are.equal("PiGoalStatusPaused", rows[1].chunks[2][3])
            assert.are.equal("PiGoalStatus", rows[8].chunks[2][3])
            assert.are.equal("PiGoalMessageLabel", rows[16].chunks[1][3])

            local header = Panel._header_lines()
            local b = assert(panel_buf())
            local lines = panel_lines()
            assert.are.equal("  ◎ Goal · paused (no_progress)", lines[2])
            assert.are.equal("  Status: paused (no_progress)", lines[header + 1])
            assert.are.equal("    #2 continue — second", lines[header + #expected])
            assert.is_truthy(panel_text():find("Objective: make tests pass", 1, true))
            assert.is_true(hls_on_line(b, header + 1).PiGoalStatusPaused)
            assert.is_true(hls_on_line(b, header + 1).PiGoalSection)
            assert.is_true(hls_on_line(b, header + 8).PiGoalStatus)
            assert.is_true(hls_on_line(b, header + 16).PiGoalMessageLabel)
            assert.is_true(hls_on_line(b, 2).PiPanelTitle)
        end)

        it("uses the status and verdict highlight groups for every state", function()
            local cases = {
                { status = "active", paused_reason = nil, status_hl = "PiGoalStatus" },
                { status = "paused", paused_reason = "user", status_hl = "PiGoalStatusPaused" },
                { status = "achieved", paused_reason = nil, status_hl = "PiGoalAchieved" },
                { status = "blocked", paused_reason = nil, status_hl = "PiGoalBlocked" },
            }
            Panel.open()
            local header = Panel._header_lines()
            for _, case in ipairs(cases) do
                goals_by_session[session] = make_goal({
                    status = case.status,
                    paused_reason = case.paused_reason,
                    last_verdict = {
                        turn = 1,
                        verdict = case.status == "blocked" and "blocked"
                            or (case.status == "achieved" and "done" or "continue"),
                        reason = "why",
                        evidence = {},
                        progress = true,
                    },
                })
                Panel._render()
                local rows = Panel._rows()
                assert.are.equal(case.status_hl, rows[1].chunks[2][3], case.status)
                assert.is_true(hls_on_line(assert(panel_buf()), header + 1)[case.status_hl], case.status)
                local verdict_hl = case.status == "blocked" and "PiGoalBlocked"
                    or (case.status == "achieved" and "PiGoalAchieved" or "PiGoalStatus")
                assert.are.equal(verdict_hl, rows[8].chunks[2][3], case.status .. " verdict")
            end
        end)

        it("renders no keybinding hint under the title when a goal is present", function()
            goals_by_session[session] = make_goal()
            Panel.open()
            assert.are.equal(3, Panel._header_lines())
            local lines = panel_lines()
            assert.are.equal("", lines[1])
            assert.are.equal("", lines[3])
            assert.are.equal("  Status: paused (no_progress)", lines[4])
            assert.is_nil(panel_text():find("? help · q close", 1, true))
        end)

        it("renders unlimited turns, missing fields and empty verdict/history", function()
            local goal = make_goal({
                status = "active",
                objective = "",
                verify = "",
                max_turns = 0,
                turns_used = 5,
                history = {},
            })
            goal.done_when = nil
            goal.evaluator_usage = nil
            goal.last_verdict = nil
            -- No budgets and no recorded spend at all (a state persisted before
            -- the fields existed): every dimension reads unlimited / zero.
            goal.turn_usage = nil
            goal.max_tokens = nil
            goal.max_cost = nil
            goal.max_wall_ms = nil
            goal.wall_ms_used = nil
            goal.last_active_at = nil
            goals_by_session[session] = goal
            Panel.open()
            assert.are.same({
                "Status: active",
                "Objective: (not set)",
                "Done when: (not set)",
                "Verify command: (not set)",
                "Budget: turns 5/unlimited · tokens 0/unlimited · cost $0.00/unlimited · wall 0s/unlimited",
                "Usage: 0 tok · $0.00 · 0s · (evaluator 0 tok · $0.00)",
                "",
                "Latest verdict: (none)",
                "",
                "History: (none)",
            }, row_lines())
        end)

        it("renders the budgets and highlights the exhausted dimension only", function()
            goals_by_session[session] = make_goal({
                status = "paused",
                paused_reason = "budget_exhausted",
                budget_hit = "tokens",
                max_turns = 0,
                max_tokens = 1200000,
                max_cost = 0,
                max_wall_ms = 0,
                turn_usage = {
                    input_tokens = 1000000,
                    output_tokens = 200000,
                    cache_read = 0,
                    cache_write = 0,
                    total_tokens = 1200000,
                    cost = 0.42,
                },
            })
            Panel.open()
            local rows = Panel._rows()
            assert.are.equal(
                "Budget: turns 3/unlimited · tokens 1.2M/1.2M · cost $0.42/unlimited · wall 12m/unlimited",
                rows[5].line
            )
            -- Only the exhausted `tokens` value is highlighted, with the same
            -- group a pause uses (no new highlight group is introduced).
            local chunks = rows[5].chunks
            assert.are.equal("PiGoalSection", chunks[1][3])
            assert.are.equal(2, #chunks, "one highlight for the exhausted dimension")
            local from, to, group = chunks[2][1], chunks[2][2], chunks[2][3]
            assert.are.equal("PiGoalStatusPaused", group)
            assert.are.equal("tokens 1.2M/1.2M", rows[5].line:sub(from + 1, to))
        end)

        it("shows the empty state when there is no goal", function()
            goals_by_session[session] = nil
            Panel.open()
            assert.are.same({}, Panel._rows())
            local text = panel_text()
            assert.are.equal("  ◎ Goal", panel_lines()[2])
            assert.is_truthy(text:find("No goal in this session", 1, true))
            assert.is_truthy(text:find("start one with /goal <objective> ...", 1, true))
            -- Like :PiTasks / :PiLoops, the hint belongs to the empty state:
            -- it appears only while no goal is listed, after a blank line.
            local lines = panel_lines()
            local hint_row = nil
            for i, line in ipairs(lines) do
                if line:find("? help · q close", 1, true) then
                    hint_row = i
                end
            end
            assert.is_not_nil(hint_row)
            assert.are.equal("", lines[hint_row - 1])
        end)

        it("titles the panel with the goal glyph and the status only", function()
            goals_by_session[session] = make_goal({ status = "active", paused_reason = nil })
            Panel.open()
            assert.are.equal("  ◎ Goal · active", panel_lines()[2])
            assert.is_nil(panel_text():find("goal0001", 1, true), "the goal id is not title material")
        end)

        it("follows labels.goal_message for the title glyph", function()
            local saved = Config.options.labels.goal_message
            Config.options.labels.goal_message = "◉"
            goals_by_session[session] = make_goal({ status = "active", paused_reason = nil })
            Panel.open()
            assert.are.equal("  ◉ Goal · active", panel_lines()[2])
            Config.options.labels.goal_message = saved
        end)

        it("moves a value that does not fit below its label as an indented block", function()
            test_panel_width = 32
            goals_by_session[session] = make_goal({
                objective = "a long objective that cannot fit beside its label",
            })
            Panel.open()
            local lines = panel_lines()
            local header = Panel._header_lines()
            -- The label keeps its own row; the value starts one level deeper and
            -- every wrapped row keeps that indent (no fallback to column 0).
            assert.are.equal("  Objective:", lines[header + 2])
            assert.are.equal("    a long objective that cannot", lines[header + 3])
            assert.are.equal("    fit beside its label", lines[header + 4])
            for i = header + 3, header + 4 do
                assert.is_truthy(lines[i]:match("^    %S"), "row " .. i .. " must hang under the block indent")
            end
        end)

        it("keeps a short value on its label's row", function()
            test_panel_width = 32
            goals_by_session[session] = make_goal({ objective = "short", done_when = "exit 0" })
            Panel.open()
            local header = Panel._header_lines()
            local lines = panel_lines()
            assert.are.equal("  Objective: short", lines[header + 2])
            assert.are.equal("  Done when: exit 0", lines[header + 3])
        end)

        it("breaks the budget between dimensions, never inside one", function()
            test_panel_width = 32
            goals_by_session[session] = make_goal()
            Panel.open()
            local lines = panel_lines()
            local header = Panel._header_lines()
            assert.are.equal("  Budget:", lines[header + 5])
            assert.are.equal("    turns 3/10", lines[header + 6])
            assert.are.equal("    tokens 1.2M/2.0M", lines[header + 7])
            assert.are.equal("    cost $0.42/$5.00", lines[header + 8])
            assert.are.equal("    wall 12m/2h", lines[header + 9])
        end)

        it("indents a nested field's block past the nested label", function()
            test_panel_width = 32
            goals_by_session[session] = make_goal({
                last_verdict = {
                    turn = 3,
                    verdict = "continue",
                    reason = "a reason long enough that it has to wrap onto several rows",
                    evidence = {},
                    progress = false,
                },
            })
            Panel.open()
            local lines = panel_lines()
            local header = Panel._header_lines()
            -- `  reason:` sits under `Latest verdict`; its block goes one level
            -- deeper again, so the nesting stays readable.
            local reason_row
            for i = header + 1, #lines do
                if lines[i] == "    reason:" then
                    reason_row = i
                    break
                end
            end
            assert.is_not_nil(reason_row, "the nested reason label keeps its own row")
            assert.is_truthy(lines[reason_row + 1]:match("^      %S"), "the nested block indents past its label")
        end)

        it("restores modifiable after rendering and warns when render fails", function()
            goals_by_session[session] = make_goal()
            Panel.open()
            local b = assert(panel_buf())
            assert.is_false(vim.bo[b].modifiable)

            vim.bo[b].modifiable = true
            Panel._render()
            assert.is_true(vim.bo[b].modifiable, "render must restore a previously modifiable buffer")
            vim.bo[b].modifiable = false
            Panel._render()
            assert.is_false(vim.bo[b].modifiable)

            vim.api.nvim_buf_set_lines = function()
                error("simulated set_lines failure")
            end
            local ok, err = pcall(Panel._render)
            vim.api.nvim_buf_set_lines = original_set_lines
            assert.is_true(ok, tostring(err))
            assert.is_false(vim.bo[b].modifiable)
            assert.is_truthy(last_warn() and last_warn():find("Goal panel render failed", 1, true))
        end)
    end)

    describe("keymaps and actions", function()
        it("registers buffer-local <Space>, e, x and q mappings", function()
            Panel.open()
            local b = assert(panel_buf())
            local expected = {
                ["<Space>"] = "Goal: pause / resume",
                e = "Goal: edit goal",
                x = "Goal: clear goal",
                q = "Goal: close panel",
                ["<Esc>"] = "Goal: close panel",
            }
            local seen = {}
            for _, map in ipairs(vim.api.nvim_buf_get_keymap(b, "n")) do
                local lhs = map.lhs == " " and "<Space>" or map.lhs
                seen[lhs] = map
            end
            for lhs, desc in pairs(expected) do
                assert.is_not_nil(seen[lhs], "missing keymap " .. lhs)
                assert.are.equal(desc, seen[lhs].desc)
            end
        end)

        it("<Space> pauses active and resumes paused/blocked, and ignores achieved", function()
            goals_by_session[session] = make_goal({ status = "active", paused_reason = nil })
            Panel.open()
            press("<Space>")
            assert.are.equal(1, #sent_commands)
            assert.are.equal("/goal pause", sent_commands[1].text)
            assert.are.equal(session, sent_commands[1].session)

            sent_commands = {}
            goals_by_session[session] = make_goal({ status = "paused", paused_reason = "user" })
            press("<Space>")
            assert.are.equal("/goal resume", sent_commands[1].text)

            sent_commands = {}
            goals_by_session[session] = make_goal({ status = "blocked", paused_reason = nil })
            press("<Space>")
            assert.are.equal("/goal resume", sent_commands[1].text)

            sent_commands = {}
            goals_by_session[session] = make_goal({ status = "achieved", paused_reason = nil })
            press("<Space>")
            assert.are.equal(0, #sent_commands, "achieved goals have no pause/resume action")

            sent_commands = {}
            goals_by_session[session] = nil
            press("<Space>")
            assert.are.equal(0, #sent_commands)
        end)

        it("e opens the edit form for the current goal", function()
            goals_by_session[session] = make_goal()
            Panel.open()
            press("e")
            assert.is_true(Panel._form_open())
            assert.are.equal("pi-goal-form", vim.bo[vim.api.nvim_get_current_buf()].filetype)
            Panel.close_form()
        end)

        it("x sends /goal clear (the backend owns the confirmation dialog)", function()
            goals_by_session[session] = make_goal({ id = "goal-confirm" })
            Panel.open()
            local confirm_called = false
            vim.fn.confirm = function()
                confirm_called = true
                return 2
            end
            press("x")
            assert.is_false(confirm_called, "panel must not double-confirm")
            assert.are.equal(1, #sent_commands)
            assert.are.equal("/goal clear", sent_commands[1].text)
            assert.are.equal(session, sent_commands[1].session)
        end)

        it("q closes the panel", function()
            Panel.open()
            assert.is_not_nil(panel_win())
            press("q")
            assert.is_nil(panel_win())
        end)

        it("? toggles a focusless help overlay that closes with the panel and on _reset", function()
            goals_by_session[session] = make_goal()
            Panel.open()
            assert.is_nil(Panel._help_win())

            press("?")
            local help = assert(Panel._help_win())
            assert.is_true(vim.api.nvim_win_is_valid(help))
            assert.is_false(vim.api.nvim_win_get_config(help).focusable)

            press("?")
            assert.is_nil(Panel._help_win())
            assert.is_false(vim.api.nvim_win_is_valid(help))

            press("?")
            local help_again = assert(Panel._help_win())
            assert.is_true(vim.api.nvim_win_is_valid(help_again))
            Panel.close()
            assert.is_nil(panel_win())
            assert.is_nil(Panel._help_win())
            assert.is_false(vim.api.nvim_win_is_valid(help_again))

            Panel.open()
            press("?")
            local help_reset = assert(Panel._help_win())
            assert.is_true(vim.api.nvim_win_is_valid(help_reset))
            Panel._reset()
            assert.is_nil(Panel._help_win())
            assert.is_false(vim.api.nvim_win_is_valid(help_reset))
            assert.is_nil(Panel.win(tab))
        end)
    end)

    describe("auto-open and state changes", function()
        it("auto-opens for an active goal in the current tab without stealing focus", function()
            Config.options.goal.panel.auto_open = true
            local goal = make_goal({ status = "active", paused_reason = nil })
            goals_by_session[session] = goal
            local prev = vim.api.nvim_get_current_win()
            Panel.on_state_change(session, goal)
            wait_for(function()
                return panel_win() ~= nil
            end, "goal panel did not auto-open")
            assert.are.equal(prev, vim.api.nvim_get_current_win(), "auto-open must restore the previous window")
            assert.is_truthy(panel_text():find("make tests pass", 1, true))
        end)

        it("opens through the chat layout hook in auto mode without changing the current window", function()
            local tasks_cfg = Config.options.tasks_panel
            local todo_cfg = Config.options.todo and Config.options.todo.panel
            local loop_cfg = Config.options.loop and Config.options.loop.panel
            local saved_goal_owc = Config.options.goal.panel.open_with_chat
            local saved_tasks = tasks_cfg and tasks_cfg.open_with_chat
            local saved_todo = todo_cfg and todo_cfg.open_with_chat
            local saved_loop = loop_cfg and loop_cfg.open_with_chat
            if tasks_cfg then
                tasks_cfg.open_with_chat = false
            end
            if todo_cfg then
                todo_cfg.open_with_chat = false
            end
            if loop_cfg then
                loop_cfg.open_with_chat = false
            end
            Config.options.goal.panel.open_with_chat = true
            goals_by_session[session] = make_goal({ status = "active", paused_reason = nil })
            local prev = vim.api.nvim_get_current_win()
            local ok, err = pcall(function()
                local Layout = require("pi.ui.chat.layout")
                assert.is_true(Layout._open_with_chat_panels())
                assert.is_not_nil(panel_win())
                assert.are.equal(prev, vim.api.nvim_get_current_win(), "open_with_chat must not steal focus")
                assert.are.equal("auto", Panel._opened_by())
            end)
            Config.options.goal.panel.open_with_chat = saved_goal_owc
            if tasks_cfg then
                tasks_cfg.open_with_chat = saved_tasks
            end
            if todo_cfg then
                todo_cfg.open_with_chat = saved_todo
            end
            if loop_cfg then
                loop_cfg.open_with_chat = saved_loop
            end
            assert.is_true(ok, tostring(err))
        end)

        it("manual open clears the closed-goal suppression while auto mode keeps it", function()
            Config.options.goal.panel.auto_open = true
            local goal = make_goal({ id = "goal-suppress", status = "active", paused_reason = nil })
            goals_by_session[session] = goal
            Panel.on_state_change(session, goal)
            wait_for(function()
                return panel_win() ~= nil
            end, "initial auto-open failed")
            Panel.close()
            assert.is_nil(panel_win())

            -- Auto mode opens the window but must not clear the closed-goal memory.
            Panel.open("auto")
            assert.is_not_nil(panel_win())
            assert.are.equal("auto", Panel._opened_by())
            Panel.close_tab(tab)
            assert.is_nil(panel_win())
            Panel.on_state_change(session, goal)
            wait_settle()
            assert.is_nil(panel_win(), "auto mode must not clear closed-goal suppression")

            -- Manual mode clears it, so a later auto-open works again.
            Panel.open()
            assert.are.equal("manual", Panel._opened_by())
            Panel.close_tab(tab)
            assert.is_nil(panel_win())
            Panel.on_state_change(session, goal)
            wait_for(function()
                return panel_win() ~= nil
            end, "manual open should clear the closed-goal suppression")
        end)

        it("does not auto-open for a non-active goal or another session", function()
            Config.options.goal.panel.auto_open = true
            local paused = make_goal({ status = "paused", paused_reason = "user" })
            goals_by_session[session] = paused
            Panel.on_state_change(session, paused)
            wait_settle()
            assert.is_nil(panel_win())

            local other = new_session("sess-other")
            local active = make_goal({ status = "active", paused_reason = nil })
            goals_by_session[other] = active
            Panel.on_state_change(other, active)
            wait_settle()
            assert.is_nil(panel_win())
        end)

        it("does not reopen the same goal after the user closes it, but opens a new goal id", function()
            Config.options.goal.panel.auto_open = true
            local first = make_goal({ id = "goal-one", status = "active", paused_reason = nil })
            goals_by_session[session] = first
            Panel.on_state_change(session, first)
            wait_for(function()
                return panel_win() ~= nil
            end)
            Panel.close()
            assert.is_nil(panel_win())

            Panel.on_state_change(session, first)
            wait_settle()
            assert.is_nil(panel_win(), "the closed goal id must stay suppressed")

            local second = make_goal({ id = "goal-two", status = "active", paused_reason = nil })
            goals_by_session[session] = second
            Panel.on_state_change(session, second)
            wait_for(function()
                return panel_win() ~= nil
            end, "a different goal id should auto-open again")
        end)

        it("refreshes an open panel when the goal changes", function()
            goals_by_session[session] = make_goal({ objective = "first objective" })
            Panel.open()
            assert.is_truthy(panel_text():find("first objective", 1, true))
            local updated = make_goal({ objective = "second objective", status = "achieved", paused_reason = nil })
            goals_by_session[session] = updated
            Panel.on_state_change(session, updated)
            wait_for(function()
                return panel_text():find("second objective", 1, true) ~= nil
            end, "open panel did not refresh")
            assert.is_nil(panel_text():find("first objective", 1, true))
            assert.is_truthy(panel_text():find("Status: achieved", 1, true))
        end)

        it("renders the empty state when the goal becomes nil", function()
            goals_by_session[session] = make_goal()
            Panel.open()
            goals_by_session[session] = nil
            Panel.on_state_change(session, nil)
            wait_for(function()
                return panel_text():find("No goal in this session", 1, true) ~= nil
            end)
        end)
    end)

    describe("pure helpers", function()
        it("parses form lines with aliases, colons in values and empty optional fields", function()
            local params, err = Panel._parse_form_lines({
                "objective: ship it",
                "done when: tests pass",
                "turns: 5",
                "verify: curl http://example.test | grep ok",
            }, 100)
            assert.is_nil(err)
            assert.are.same({
                objective = "ship it",
                done_when = "tests pass",
                turns = 5,
                tokens = 0,
                cost = 0,
                wall = 0,
                verify = "curl http://example.test | grep ok",
            }, params)

            params, err = Panel._parse_form_lines({
                " OBJECTIVE :  foo: bar  ",
                "Done_When: ",
                "Turns: 0",
                "Verify: echo a:b",
            }, 100)
            assert.is_nil(err)
            assert.are.same({
                objective = "foo: bar",
                done_when = "",
                turns = 0,
                tokens = 0,
                cost = 0,
                wall = 0,
                verify = "echo a:b",
            }, params)

            params, err = Panel._parse_form_lines({
                "objective: only",
                "turns:",
            }, 42)
            assert.is_nil(err)
            assert.are.equal(42, params.turns)
            assert.are.equal("", params.done_when)
            assert.are.equal("", params.verify)
            assert.are.equal(0, params.tokens)
            assert.are.equal(0, params.cost)
            assert.are.equal(0, params.wall)
        end)

        it("parses the budget rows of the line protocol", function()
            local params, err = Panel._parse_form_lines({
                "objective: ship it",
                "tokens: 1500000",
                "cost: 2.50",
                "time: 2h",
            }, 100)
            assert.is_nil(err)
            assert.are.equal(1500000, params.tokens)
            assert.are.equal(2.5, params.cost)
            assert.are.equal(7200000, params.wall)

            params, err = Panel._parse_form_lines({ "objective: ship it", "wall: 90m" }, 100)
            assert.is_nil(err)
            assert.are.equal(5400000, params.wall, "the wall alias is accepted too")
        end)

        it("validates objective and turns and falls back on an invalid default", function()
            local params, err, field = Panel._parse_form_lines({
                "objective:   ",
                "done when: x",
            })
            assert.is_nil(params)
            assert.are.equal("objective is required", err)
            assert.are.equal("objective", field)

            params, err, field = Panel._parse_form_lines({ "done when: x" })
            assert.is_nil(params)
            assert.are.equal("objective is required", err)
            assert.are.equal("objective", field)

            for _, bad in ipairs({ "abc", "-1", "1.5" }) do
                params, err, field = Panel._parse_form_lines({
                    "objective: x",
                    "turns: " .. bad,
                })
                assert.is_nil(params, bad)
                assert.are.equal("turns must be a non-negative integer", err)
                assert.are.equal("turns", field, bad)
            end

            for _, default in ipairs({ nil, -1, 1.5, "bad" }) do
                params, err, field = Panel._parse_form_lines({ "objective: x", "turns:" }, default)
                assert.is_nil(err)
                assert.is_nil(field)
                assert.are.equal(100, params.turns)
            end

            params, err, field = Panel._parse_form_lines("not a table")
            assert.is_nil(params)
            assert.are.equal("invalid form", err)
            assert.is_nil(field)
        end)

        it("encodes base64url without padding for known vectors", function()
            local vectors = {
                [""] = "",
                ["{}"] = "e30",
                ['{"a":1}'] = "eyJhIjoxfQ",
                ["hello"] = "aGVsbG8",
                ["a"] = "YQ",
                ["ab"] = "YWI",
                ["abc"] = "YWJj",
                ["✓"] = "4pyT",
            }
            for plain, encoded in pairs(vectors) do
                assert.are.equal(encoded, Panel._base64url_encode(plain), plain)
                assert.are.equal(plain, decode_base64url(encoded), encoded)
            end
        end)
    end)

    -- The `/goal edit` float, driven through its real buffer-local maps: `j`/`k`
    -- move the rows, `<CR>` edits the selected field through the shared input
    -- dialog (or submits on the Save goal row), `s` submits, `q`/`<Esc>` cancel.
    -- The dialog is stubbed (it has its own spec); what matters here is the
    -- options the form passes and what it does with the answer.
    describe("edit form", function()
        local Dialog = require("pi.ui.dialog")
        local real_input = Dialog.input
        ---@type table[] Options of every stubbed input-dialog call
        local dialog_calls
        ---@type any Answer for the next input dialog (nil = cancelled)
        local dialog_answer

        --- Selectable rows in the order `j`/`k` walk them.
        ---@type table<string, integer>
        local FORM_ORDER =
            { objective = 1, done_when = 2, turns = 3, tokens = 4, cost = 5, time = 6, verify = 7, save = 8 }

        --- Move the selection with the real j/k maps (never a setter).
        ---@param key string
        local function select_row(key)
            local current = assert(FORM_ORDER[Panel._form_field()], "no form row selected")
            local target = assert(FORM_ORDER[key], "unknown form row " .. tostring(key))
            for _ = 1, math.abs(target - current) do
                press(target > current and "j" or "k")
            end
            assert.are.equal(key, Panel._form_field())
        end

        ---@return string[]
        local function form_rows()
            return Panel._form_rows() or {}
        end

        ---@return string
        local function form_text()
            return table.concat(form_rows(), "\n")
        end

        --- Row indices (0-based) carrying the selected-row line highlight.
        ---@param buf integer
        ---@return integer[]
        local function selected_rows(buf)
            local out = {}
            local ns = vim.api.nvim_create_namespace("pi-goal-panel")
            for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
                local details = mark[4]
                if details and details.line_hl_group == "PiGoalFormSelected" then
                    out[#out + 1] = mark[2]
                end
            end
            return out
        end

        ---@return integer[]
        local function form_wins()
            local out = {}
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "pi-goal-form" then
                    out[#out + 1] = win
                end
            end
            return out
        end

        --- Open the input dialog for `key` through the form's `<CR>` map.
        ---@param key string
        ---@param answer any nil cancels, a function is called with the dialog opts
        ---@return table opts Options the form passed to the dialog
        local function edit_field(key, answer)
            select_row(key)
            local before = #dialog_calls
            dialog_answer = answer
            press("<CR>")
            assert.are.equal(before + 1, #dialog_calls, "the input dialog must open for " .. key)
            return dialog_calls[#dialog_calls]
        end

        --- Decode the `/goal __update <base64url(json)>` payload of a sent command.
        ---@param index? integer
        ---@return table
        local function decoded_sent(index)
            local call = assert(sent_commands[index or #sent_commands], "no goal update was sent")
            local encoded = assert(
                call.text:match("^/goal __update ([%w_%-]+)$"),
                "not a goal update command: " .. tostring(call.text)
            )
            return vim.json.decode(decode_base64url(encoded))
        end

        before_each(function()
            dialog_calls = {}
            dialog_answer = nil
            Dialog.input = function(opts, callback)
                dialog_calls[#dialog_calls + 1] = opts
                local answer = dialog_answer
                if type(answer) == "function" then
                    answer = answer(opts)
                end
                callback(answer)
            end
        end)

        after_each(function()
            Panel.close_form()
            Dialog.input = real_input
            vim.cmd("stopinsert")
        end)

        it("opens a read-only, normal-mode-only float titled Edit goal", function()
            goals_by_session[session] = make_goal()
            local origin = vim.api.nvim_get_current_win()
            assert.is_true(Panel.open_form(session))
            assert.is_true(Panel._form_open())
            local win = vim.api.nvim_get_current_win()
            local buf = vim.api.nvim_get_current_buf()
            assert.are.equal(win, vim.api.nvim_get_current_win())
            assert.are.equal("pi-goal-form", vim.bo[buf].filetype)
            assert.are.equal("nofile", vim.bo[buf].buftype)
            assert.is_false(vim.bo[buf].modifiable)
            assert.are.equal(-1, vim.bo[buf].undolevels)
            assert.are.equal(" Edit goal ", title_text(win))
            assert.is_true(#form_rows() > 0)
            assert.are_not.equal(origin, win)

            -- The buffer is read-only: an edit attempt is an error, never a
            -- silent change of the row text.
            assert.is_false(pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, { "x" }))

            -- Insert mode is refused (a late `startinsert` aimed at the chat
            -- prompt must not turn this buffer's keys into E21).
            vim.cmd("startinsert")
            assert.is_true(
                vim.wait(2000, function()
                    return vim.fn.mode() == "n"
                end),
                "insert mode was not refused"
            )
            press("j")
            assert.are.equal("done_when", Panel._form_field())
        end)

        it("binds the form keys in normal mode only, with the Goal form description prefix", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))
            local buf = vim.api.nvim_get_current_buf()
            local expected = {
                j = "next field",
                k = "previous field",
                ["<cr>"] = "edit field / save",
                s = "save goal",
                q = "cancel",
                ["<esc>"] = "cancel",
            }
            local seen = {}
            for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
                local lhs = map.lhs:lower()
                seen[lhs] = map
                if expected[lhs] then
                    assert.are.equal("Goal form: " .. expected[lhs], map.desc, lhs)
                end
            end
            for lhs, desc in pairs(expected) do
                assert.is_not_nil(seen[lhs], "missing keymap " .. lhs)
                assert.are.equal("Goal form: " .. desc, seen[lhs].desc, lhs)
            end
            -- The previous edit-in-place model's keys are gone for good.
            for _, gone in ipairs({ "<c-s>", "<tab>", "<s-tab>" }) do
                assert.is_nil(seen[gone], "stale keymap " .. gone)
            end
            assert.are.equal(0, #vim.api.nvim_buf_get_keymap(buf, "i"), "the form has no insert-mode mappings")
        end)

        it("renders the seven value rows, the Save goal row, the hint and the key hint", function()
            goals_by_session[session] = make_goal({
                objective = "make tests pass",
                done_when = "exit 0",
                max_turns = 10,
                max_tokens = 2000000,
                max_cost = 5,
                max_wall_ms = 7200000,
                verify = "make test",
            })
            assert.is_true(Panel.open_form(session))
            assert.are.same({
                "Objective:    make tests pass",
                "Done when:    exit 0",
                "Turns:        10",
                "Tokens:       2000000",
                "Cost:         5",
                "Time:         2h",
                "Verify:       make test",
                "Save goal",
                "  required; multiline allowed",
                "j/k move · <CR> edit · s save · q cancel",
            }, form_rows())
            assert.are.equal("j/k move · <CR> edit · s save · q cancel", Panel._form_hint())
            assert.is_nil(form_text():find("Error:", 1, true))
            assert.are.same({
                objective = "make tests pass",
                done_when = "exit 0",
                turns = "10",
                tokens = "2000000",
                cost = "5",
                time = "2h",
                verify = "make test",
            }, Panel._form_values())
            -- Every row is on screen, not scrolled out of the float.
            assert.is_true(vim.api.nvim_win_get_height(vim.api.nvim_get_current_win()) >= #form_rows())
        end)

        it("renders empty optional values and the (default N) placeholder for blank turns", function()
            local goal = make_goal({ max_turns = 0 })
            goal.done_when = nil
            goal.verify = nil
            goals_by_session[session] = goal
            Config.options.goal.default_turns = 7
            assert.is_true(Panel.open_form(session))
            assert.are.same({
                "Objective:    make tests pass",
                "Done when:    ",
                "Turns:        0",
                "Tokens:       2000000",
                "Cost:         5",
                "Time:         2h",
                "Verify:       ",
                "Save goal",
                "  required; multiline allowed",
                "j/k move · <CR> edit · s save · q cancel",
            }, form_rows())

            edit_field("turns", "")
            assert.are.equal("", Panel._form_values().turns)
            assert.are.equal("Turns:        (default 7)", form_rows()[3])
            assert.is_nil(form_text():find("Error:", 1, true), "a blank turns value is valid")
            press("s")
            assert.are.equal(7, decoded_sent(1).turns)
        end)

        it("moves with j and k without wrapping and line-highlights the selected row", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))
            local win = vim.api.nvim_get_current_win()
            local buf = vim.api.nvim_get_current_buf()
            assert.are.equal("objective", Panel._form_field())
            assert.are.same({ 0 }, selected_rows(buf))
            assert.are.same({ 1, 0 }, vim.api.nvim_win_get_cursor(win))

            press("k")
            assert.are.equal("objective", Panel._form_field(), "k on the first row must clamp")
            assert.are.same({ 0 }, selected_rows(buf))

            press("j", 2)
            assert.are.equal("turns", Panel._form_field())
            assert.are.same({ 2 }, selected_rows(buf))
            assert.are.same({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
            assert.are.equal("  non-negative integer; empty = default", form_rows()[9])

            press("j")
            assert.are.equal("tokens", Panel._form_field())
            assert.are.equal("  non-negative integer; empty = unlimited", form_rows()[9])
            press("j")
            assert.are.equal("cost", Panel._form_field())
            assert.are.equal("  USD amount like 2.50; empty = unlimited", form_rows()[9])
            press("j")
            assert.are.equal("time", Panel._form_field())
            assert.are.equal("  duration like 90s, 10m, 2h, 1d; empty = unlimited", form_rows()[9])

            press("j", 10)
            assert.are.equal("save", Panel._form_field(), "j must clamp on the Save goal row")
            assert.are.same({ 7 }, selected_rows(buf))
            assert.are.equal("  save the goal and close the form", form_rows()[9])
            press("j")
            assert.are.equal("save", Panel._form_field())
            press("k")
            assert.are.equal("verify", Panel._form_field())
            assert.are.same({ 6 }, selected_rows(buf))
        end)

        it("opens the input dialog with the raw default and multiline only for the objective", function()
            goals_by_session[session] = make_goal({
                objective = "line one\nline two",
                done_when = "exit 0",
                max_turns = 10,
                verify = "make test",
            })
            assert.is_true(Panel.open_form(session))
            local cases = {
                {
                    key = "objective",
                    title = "Goal: Objective",
                    default = "line one\nline two",
                    multiline = true,
                    answer = "new\nobjective",
                },
                {
                    key = "done_when",
                    title = "Goal: Done when",
                    default = "exit 0",
                    multiline = false,
                    answer = "all green",
                },
                { key = "turns", title = "Goal: Turns", default = "10", multiline = false, answer = "7" },
                { key = "tokens", title = "Goal: Tokens", default = "2000000", multiline = false, answer = "1500000" },
                { key = "cost", title = "Goal: Cost", default = "5", multiline = false, answer = "2.5" },
                { key = "time", title = "Goal: Time", default = "2h", multiline = false, answer = "90m" },
                {
                    key = "verify",
                    title = "Goal: Verify",
                    default = "make test",
                    multiline = false,
                    answer = "make check",
                },
            }
            for _, case in ipairs(cases) do
                local opts = edit_field(case.key, case.answer)
                assert.are.equal(case.title, opts.title, case.key)
                assert.are.equal(case.default, opts.default, case.key)
                if case.multiline then
                    assert.is_true(opts.multiline, case.key)
                else
                    assert.is_falsy(opts.multiline, case.key)
                end
            end
            assert.are.same({
                objective = "new\nobjective",
                done_when = "all green",
                turns = "7",
                tokens = "1500000",
                cost = "2.5",
                time = "90m",
                verify = "make check",
            }, Panel._form_values())

            -- A cancelled dialog (nil) keeps the value it was opened with.
            local opts = edit_field("done_when", nil)
            assert.are.equal("Goal: Done when", opts.title)
            assert.are.equal("all green", Panel._form_values().done_when)
            assert.is_true(Panel._form_open())
            assert.is_nil(form_text():find("Error:", 1, true))
        end)

        it("keeps a multiline objective in the payload and flattens its row", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))
            edit_field("objective", "line one\nline two")
            assert.are.equal("Objective:    line one line two", form_rows()[1])
            assert.is_nil(form_rows()[1]:find("\n", 1, true))

            press("s")
            assert.are.equal(1, #sent_commands)
            assert.are.equal("line one\nline two", decoded_sent(1).objective)
            assert.is_false(Panel._form_open())
        end)

        it("prefills the goal, submits on <CR> over Save goal and restores focus", function()
            goals_by_session[session] = make_goal({
                objective = "old\nobjective\tvalue",
                done_when = "old done",
                max_turns = 10,
                verify = "old verify",
            })
            local origin = vim.api.nvim_get_current_win()
            assert.is_true(Panel.open_form(session))
            local win = vim.api.nvim_get_current_win()
            local buf = vim.api.nvim_get_current_buf()
            assert.are.equal("Objective:    old objective value", form_rows()[1])
            assert.are.same({
                objective = "old\nobjective\tvalue",
                done_when = "old done",
                turns = "10",
                tokens = "2000000",
                cost = "5",
                time = "2h",
                verify = "old verify",
            }, Panel._form_values())

            edit_field("objective", "new objective")
            edit_field("done_when", "all green")
            edit_field("turns", "7")
            edit_field("tokens", "1000000")
            edit_field("cost", "1.25")
            edit_field("time", "30m")
            edit_field("verify", "make test && echo ok")
            select_row("save")
            press("<CR>")

            assert.are.equal(1, #sent_commands)
            assert.are.equal(session, sent_commands[1].session)
            assert.are.same({
                objective = "new objective",
                done_when = "all green",
                turns = 7,
                tokens = 1000000,
                cost = 1.25,
                wall = 1800000,
                verify = "make test && echo ok",
            }, decoded_sent(1))
            assert.is_false(Panel._form_open())
            assert.is_nil(Panel._form_rows())
            assert.is_nil(Panel._form_values())
            assert.is_false(vim.api.nvim_win_is_valid(win))
            assert.is_false(vim.api.nvim_buf_is_valid(buf))
            assert.are.equal(origin, vim.api.nvim_get_current_win())
        end)

        it("submits from any row with s", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))
            edit_field("turns", "4")
            assert.are.equal("turns", Panel._form_field())
            press("s")
            assert.are.equal(1, #sent_commands)
            assert.are.equal(4, decoded_sent(1).turns)
            assert.is_false(Panel._form_open())
        end)

        it("validates live in the Error line without notifying", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))
            edit_field("objective", "")
            local lines = form_rows()
            -- hint, Error line, key hint: the error sits directly above the hint.
            assert.are.equal("Error: objective is required", lines[#lines - 1])
            assert.is_nil(lines[#lines - 2]:find("Error:", 1, true))
            assert.are.equal(Panel._form_hint(), lines[#lines])
            assert.is_true(Panel._form_open())
            assert.are.equal(0, #sent_commands)
            assert.are.equal(0, #notify_log, "validation must not notify")

            edit_field("objective", "ship it")
            assert.is_nil(form_text():find("Error:", 1, true))

            edit_field("turns", "nope")
            assert.is_truthy(form_text():find("Error: turns must be a non-negative integer", 1, true))
            assert.are.equal("Turns:        nope", form_rows()[3])
            assert.are.equal(0, #notify_log)
            assert.are.equal(0, #sent_commands)
        end)

        it("keeps the form open and selects the offending field when a submit is invalid", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))
            local buf = vim.api.nvim_get_current_buf()

            edit_field("objective", "")
            select_row("save")
            press("s")
            assert.are.equal(0, #sent_commands)
            assert.is_true(Panel._form_open())
            assert.are.equal("objective", Panel._form_field())
            assert.are.same({ 0 }, selected_rows(buf))
            assert.is_truthy(form_text():find("Error: objective is required", 1, true))

            edit_field("objective", "ship it")
            edit_field("turns", "1.5")
            select_row("save")
            press("<CR>")
            assert.are.equal(0, #sent_commands)
            assert.is_true(Panel._form_open())
            assert.are.equal("turns", Panel._form_field())
            assert.are.same({ 2 }, selected_rows(buf))
            assert.are.equal(0, #notify_log)
        end)

        it("keeps the form open with an Error line when the goal update is not sent", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))

            send_result = false
            press("s")
            assert.are.equal(1, #sent_commands)
            assert.is_true(Panel._form_open())
            assert.is_truthy(form_text():find("Error: the goal update was not sent", 1, true))

            -- A throwing send path is reported too (the module owns the notify).
            local real_send = goal_stub.send_command
            goal_stub.send_command = function()
                error("boom")
            end
            local ok = pcall(press, "s")
            goal_stub.send_command = real_send
            assert.is_true(ok)
            assert.is_true(Panel._form_open())
            assert.are.equal(1, #sent_commands, "the throwing stub never records a command")
            assert.is_truthy(form_text():find("Error: the goal update was not sent", 1, true))
            assert.is_truthy(last_warn() and last_warn():find("Failed to send goal command: ", 1, true))
            assert.is_truthy(last_warn():find("boom", 1, true))

            send_result = true
            press("s")
            assert.are.equal(2, #sent_commands)
            assert.is_false(Panel._form_open())
            assert.is_nil(form_text():find("Error:", 1, true))
        end)

        it("cancels with q and Esc without sending and restores the origin window", function()
            goals_by_session[session] = make_goal()
            local origin = vim.api.nvim_get_current_win()
            assert.is_true(Panel.open_form(session))
            local win = vim.api.nvim_get_current_win()
            local buf = vim.api.nvim_get_current_buf()

            press("q")
            assert.are.equal(0, #sent_commands)
            assert.is_false(Panel._form_open())
            assert.is_nil(Panel._form_rows())
            assert.is_nil(Panel._form_field())
            assert.is_false(vim.api.nvim_win_is_valid(win))
            assert.is_false(vim.api.nvim_buf_is_valid(buf))
            assert.are.equal(origin, vim.api.nvim_get_current_win())
            assert.are.equal("n", vim.fn.mode())

            assert.is_true(Panel.open_form(session))
            press("<Esc>")
            assert.are.equal(0, #sent_commands)
            assert.is_false(Panel._form_open())
            assert.are.equal(origin, vim.api.nvim_get_current_win())
            assert.has_no.errors(function()
                Panel.close_form()
                Panel.close_form()
            end)
        end)

        it("restores insert mode when the form was opened from insert mode", function()
            goals_by_session[session] = make_goal()
            local origin = vim.api.nvim_get_current_win()
            -- Insert MODE itself cannot persist headlessly (gotcha G5), so the
            -- single `vim.fn.mode()` call `open_form` makes to record
            -- `was_insert` is answered here. The observable half is the
            -- `startinsert` the close path issues, captured like
            -- tests/sessions_row_insert_spec.lua does.
            local real_mode = vim.fn.mode
            rawset(vim.fn, "mode", function()
                return "i"
            end)
            local ok, err = pcall(Panel.open_form, session)
            rawset(vim.fn, "mode", real_mode)
            assert.is_true(ok, tostring(err))
            assert.is_true(Panel._form_open())

            local commands = {}
            local real_cmd = vim.cmd
            vim.cmd = function(input)
                commands[#commands + 1] = type(input) == "string" and input or tostring(input[1])
                return real_cmd(input)
            end
            local pressed, press_err = pcall(press, "q")
            assert.is_true(pressed, tostring(press_err))
            assert.is_true(
                vim.wait(2000, function()
                    return vim.tbl_contains(commands, "startinsert")
                end),
                "cancel must restore insert mode"
            )
            vim.cmd = real_cmd

            assert.is_false(Panel._form_open())
            assert.are.equal(origin, vim.api.nvim_get_current_win())
            vim.cmd("stopinsert")
        end)

        it("cancels when the float is closed by another means", function()
            goals_by_session[session] = make_goal()
            local origin = vim.api.nvim_get_current_win()
            assert.is_true(Panel.open_form(session))
            local win = vim.api.nvim_get_current_win()
            local buf = vim.api.nvim_get_current_buf()

            vim.api.nvim_win_close(win, true)
            assert.is_false(Panel._form_open())
            assert.is_nil(Panel._form_rows())
            assert.is_false(vim.api.nvim_buf_is_valid(buf))
            assert.are.equal(0, #sent_commands)
            assert.are.equal(origin, vim.api.nvim_get_current_win())
        end)

        it("focuses the open form instead of opening a second one", function()
            goals_by_session[session] = make_goal()
            local origin = vim.api.nvim_get_current_win()
            assert.is_true(Panel.open_form(session))
            local win = vim.api.nvim_get_current_win()
            local buf = vim.api.nvim_get_current_buf()
            vim.api.nvim_set_current_win(origin)

            assert.is_true(Panel.open_form(session))
            assert.are.equal(1, #form_wins(), "one form per tab")
            assert.are.equal(win, vim.api.nvim_get_current_win())
            assert.are.equal(buf, vim.api.nvim_get_current_buf())
        end)

        it("refuses to open without a goal", function()
            goals_by_session[session] = nil
            assert.is_false(Panel.open_form(session))
            assert.is_false(Panel._form_open())
            assert.is_nil(Panel._form_values())
            assert.are.equal(0, #form_wins())
            assert.is_truthy(last_warn() and last_warn():find("No goal to edit", 1, true))
        end)

        it("validates the budget rows live and selects the offending one on submit", function()
            goals_by_session[session] = make_goal()
            assert.is_true(Panel.open_form(session))
            local buf = vim.api.nvim_get_current_buf()

            edit_field("tokens", "1.5")
            assert.is_truthy(form_text():find("Error: tokens must be a non-negative integer", 1, true))
            edit_field("tokens", "2000000")
            edit_field("cost", "cheap")
            assert.is_truthy(form_text():find("Error: cost must be a non-negative number", 1, true))
            edit_field("cost", "2.5")
            edit_field("time", "5")
            assert.is_truthy(form_text():find("Error: time must be a duration like 90s, 10m, 2h or 1d", 1, true))

            select_row("save")
            press("s")
            assert.are.equal(0, #sent_commands)
            assert.is_true(Panel._form_open())
            assert.are.equal("time", Panel._form_field())
            assert.are.same({ 5 }, selected_rows(buf))

            -- Blank budgets are valid and mean unlimited (0).
            edit_field("time", "")
            edit_field("tokens", "")
            edit_field("cost", "")
            assert.are.equal("Tokens:       (unlimited)", form_rows()[4])
            assert.are.equal("Cost:         (unlimited)", form_rows()[5])
            assert.are.equal("Time:         (unlimited)", form_rows()[6])
            press("s")
            assert.are.equal(1, #sent_commands)
            assert.are.equal(0, decoded_sent(1).tokens)
            assert.are.equal(0, decoded_sent(1).cost)
            assert.are.equal(0, decoded_sent(1).wall)
        end)

        it("validates values in memory and names the offending field", function()
            local params, err, field = Panel._parse_form_values({
                objective = "  ",
                done_when = "x",
                turns = "3",
                verify = "y",
            }, 100)
            assert.is_nil(params)
            assert.are.equal("objective is required", err)
            assert.are.equal("objective", field)

            params, err, field = Panel._parse_form_values({ turns = "3" }, 100)
            assert.is_nil(params)
            assert.are.equal("objective is required", err)
            assert.are.equal("objective", field)

            for _, bad in ipairs({ "abc", "-1", "1.5" }) do
                params, err, field = Panel._parse_form_values({ objective = "x", turns = bad }, 100)
                assert.is_nil(params, bad)
                assert.are.equal("turns must be a non-negative integer", err, bad)
                assert.are.equal("turns", field, bad)
            end

            for _, default in ipairs({ nil, -1, 1.5, "bad" }) do
                params, err, field = Panel._parse_form_values({ objective = "x", turns = "  " }, default)
                assert.is_nil(err)
                assert.is_nil(field)
                assert.are.equal(100, params.turns)
            end

            params, err, field = Panel._parse_form_values({
                objective = " ship it ",
                done_when = " tests pass ",
                turns = "",
                verify = " make test ",
            }, 12)
            assert.is_nil(err)
            assert.is_nil(field)
            assert.are.same({
                objective = "ship it",
                done_when = "tests pass",
                turns = 12,
                tokens = 0,
                cost = 0,
                wall = 0,
                verify = "make test",
            }, params)

            -- The three spend budgets: blank = unlimited (0), a duration turns
            -- into milliseconds.
            params, err, field = Panel._parse_form_values({
                objective = "x",
                tokens = "2000000",
                cost = "2.50",
                time = "2h",
            }, 100)
            assert.is_nil(err)
            assert.is_nil(field)
            assert.are.same({
                objective = "x",
                done_when = "",
                turns = 100,
                tokens = 2000000,
                cost = 2.5,
                wall = 7200000,
                verify = "",
            }, params)

            for _, bad in ipairs({ "abc", "-1", "1.5" }) do
                params, err, field = Panel._parse_form_values({ objective = "x", tokens = bad }, 100)
                assert.is_nil(params, bad)
                assert.are.equal("tokens must be a non-negative integer", err, bad)
                assert.are.equal("tokens", field, bad)
            end

            for _, bad in ipairs({ "abc", "-1", "1e5", "5$" }) do
                params, err, field = Panel._parse_form_values({ objective = "x", cost = bad }, 100)
                assert.is_nil(params, bad)
                assert.are.equal("cost must be a non-negative number", err, bad)
                assert.are.equal("cost", field, bad)
            end

            for _, bad in ipairs({ "5", "2w", "2h30m", "-2h" }) do
                params, err, field = Panel._parse_form_values({ objective = "x", time = bad }, 100)
                assert.is_nil(params, bad)
                assert.are.equal("time must be a duration like 90s, 10m, 2h or 1d", err, bad)
                assert.are.equal("time", field, bad)
            end

            params, err, field = Panel._parse_form_values("not a table")
            assert.is_nil(params)
            assert.are.equal("invalid form", err)
            assert.is_nil(field)
        end)
    end)

    describe("_reset", function()
        it("closes panel windows and form floats, clears the form and drops the shared buffer", function()
            goals_by_session[session] = make_goal()
            Panel.open()
            local win = assert(panel_win())
            local buf = assert(panel_buf())
            Panel.open_form(session)
            assert.is_true(Panel._form_open())
            local form_win = vim.api.nvim_get_current_win()
            local form_buf = vim.api.nvim_get_current_buf()
            Panel._reset()
            assert.is_false(vim.api.nvim_win_is_valid(win))
            assert.is_false(vim.api.nvim_buf_is_valid(buf))
            assert.is_false(vim.api.nvim_win_is_valid(form_win))
            assert.is_false(vim.api.nvim_buf_is_valid(form_buf))
            assert.is_false(Panel._form_open())
            assert.is_nil(Panel._form_field())
            assert.is_nil(Panel._form_values())
            assert.is_nil(Panel._form_rows())
            assert.is_nil(Panel.win(tab))
        end)
    end)
end)
