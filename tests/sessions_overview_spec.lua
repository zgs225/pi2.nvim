-- Unit tests for pi.ui.sessions (:PiSessions overview): status derivation,
-- line formatting/highlight chunks, row building, and the shared-buffer
-- open/render/toggle lifecycle. Window opening is exercised headlessly.

local Ft = require("pi.filetypes")
local SessionList = require("pi.ui.sessions")
local Sidebar = require("pi.ui.sidebar")

--- Build a fake pi.Session with just enough surface for the list.
---@param opts? { running?: boolean, streaming?: boolean, compacting?: boolean, verb?: string, tab?: integer, title_status?: string }
local function fake_session(opts)
    opts = opts or {}
    return {
        tab = opts.tab or 1000,
        rpc = {
            is_running = function()
                return opts.running ~= false
            end,
            stop = function() end,
            send = function()
                return true
            end,
        },
        chat = {
            is_streaming = function()
                return opts.streaming == true
            end,
            is_compacting = function()
                return opts.compacting == true
            end,
            active_verb = function()
                return opts.verb
            end,
            extension_status = function(_, key)
                if key == "pi-title" then
                    return opts.title_status
                end
                return nil
            end,
        },
    }
end

--- Fake session whose rpc:send captures the get_state callback instead of
--- sending, so tests control when the response arrives. `send_count` tracks
--- fetches; `respond(data)` delivers a response to the oldest in-flight one.
---@param opts? table see fake_session
local function fetchable_session(opts)
    local s = fake_session(opts)
    ---@type function[]
    local in_flight = {}
    s.send_count = 0
    s.rpc.send = function(_, req, cb)
        assert.are.equal("get_state", req.type)
        s.send_count = s.send_count + 1
        table.insert(in_flight, cb)
        return true
    end
    s.respond = function(data)
        local cb = table.remove(in_flight, 1)
        assert.is_not.is_nil(cb, "no name fetch in flight")
        cb({ success = true, data = data or {} })
        -- The handler schedules the cache write; pump the event loop.
        vim.wait(100, function()
            return false
        end)
    end
    return s
end

describe("sessions overview", function()
    before_each(function()
        SessionList._reset()
    end)

    after_each(function()
        -- Close any list window we opened, then drop module state.
        pcall(SessionList.close)
        SessionList._reset()
        Sidebar._reset()
    end)

    describe("status_of", function()
        it("is exited when the process is not running", function()
            assert.are.equal("exited", SessionList.status_of(fake_session({ running = false })))
        end)

        it("is compacting while compaction runs, even if streaming", function()
            assert.are.equal("compacting", SessionList.status_of(fake_session({ streaming = true, compacting = true })))
        end)

        it("is busy while streaming", function()
            assert.are.equal("busy", SessionList.status_of(fake_session({ streaming = true })))
        end)

        it("is idle otherwise", function()
            assert.are.equal("idle", SessionList.status_of(fake_session()))
        end)

        it("reflects detached sub-session agent activity", function()
            local detached = fake_session()
            detached.chat = nil
            detached._detached_busy = true
            assert.are.equal("busy", SessionList.status_of(detached))
            detached._detached_busy = false
            detached._detached_compacting = true
            assert.are.equal("compacting", SessionList.status_of(detached))
        end)
    end)

    describe("dot_hl", function()
        it("blinks between the busy color and dim", function()
            local row = { status = "busy", attention = 0 }
            assert.are.equal("PiSessionsListBusy", SessionList.dot_hl(row, 0))
            assert.are.equal("PiSessionsListDotDim", SessionList.dot_hl(row, 1))
        end)

        it("blinks at half speed while compacting", function()
            local row = { status = "compacting", attention = 0 }
            assert.are.equal("PiSessionsListCompacting", SessionList.dot_hl(row, 0))
            assert.are.equal("PiSessionsListCompacting", SessionList.dot_hl(row, 1))
            assert.are.equal("PiSessionsListDotDim", SessionList.dot_hl(row, 2))
        end)

        it("is steady for idle and exited; attention wins over busy", function()
            assert.are.equal("PiSessionsListIdle", SessionList.dot_hl({ status = "idle", attention = 0 }, 1))
            assert.are.equal("PiSessionsListExited", SessionList.dot_hl({ status = "exited", attention = 0 }, 0))
            assert.are.equal("PiStatusLineAttention", SessionList.dot_hl({ status = "busy", attention = 2 }, 1))
        end)

        it("marks a session blocked on ask with its own steady highlight", function()
            -- Not the busy blink and not the generic attention colour: the model
            -- is stalled on the reader, so the same frame on every tick.
            local row = { status = "busy", attention = 1, ask = 1 }
            assert.are.equal("PiSessionsListAsk", SessionList.dot_hl(row, 0))
            assert.are.equal("PiSessionsListAsk", SessionList.dot_hl(row, 1))
            -- done / attention lose to it, an unseen error still wins
            assert.are.equal(
                "PiSessionsListAsk",
                SessionList.dot_hl({ status = "idle", done = true, attention = 1, ask = 1 }, 0)
            )
            assert.are.equal(
                "PiSessionsListError",
                SessionList.dot_hl({ status = "idle", error = true, attention = 1, ask = 1 }, 0)
            )
            -- no ask pending: the generic attention colour is back
            assert.are.equal("PiStatusLineAttention", SessionList.dot_hl({ status = "idle", attention = 1 }, 0))
        end)

        it("blinks green for an unseen finished turn, red for an unseen error", function()
            local done = { status = "idle", attention = 0, done = true, error = false }
            assert.are.equal("PiSessionsListDone", SessionList.dot_hl(done, 0))
            assert.are.equal("PiSessionsListDotDim", SessionList.dot_hl(done, 1))
            local err = { status = "idle", attention = 0, done = false, error = true }
            assert.are.equal("PiSessionsListError", SessionList.dot_hl(err, 0))
            assert.are.equal("PiSessionsListDotDim", SessionList.dot_hl(err, 1))
            -- error outranks done and attention; exited outranks everything
            assert.are.equal(
                "PiSessionsListError",
                SessionList.dot_hl({ status = "idle", attention = 1, done = true, error = true }, 0)
            )
            assert.are.equal(
                "PiSessionsListExited",
                SessionList.dot_hl({ status = "exited", attention = 1, done = true, error = true }, 0)
            )
        end)

        it("follows the sub-session active/inactive matrix", function()
            local function child(opts)
                return vim.tbl_extend("force", { depth = 1, attention = 0 }, opts or {})
            end

            -- 1. active busy -> blink (blue overlay applied by current-tab marker)
            local active_busy = child({ status = "busy", is_current_view = true })
            assert.are.equal("PiSessionsListBusy", SessionList.dot_hl(active_busy, 0))
            assert.are.equal("PiSessionsListDotDim", SessionList.dot_hl(active_busy, 1))

            -- 2. active idle -> steady gray base (blue overlay steady)
            local active_idle = child({ status = "idle", is_current_view = true })
            assert.are.equal("PiSessionsListIdle", SessionList.dot_hl(active_idle, 0))
            assert.are.equal("PiSessionsListIdle", SessionList.dot_hl(active_idle, 1))

            -- 3. inactive busy -> blink yellow
            local inactive_busy = child({ status = "busy", is_current_view = false })
            assert.are.equal("PiSessionsListBusy", SessionList.dot_hl(inactive_busy, 0))
            assert.are.equal("PiSessionsListDotDim", SessionList.dot_hl(inactive_busy, 1))

            -- 4. inactive idle -> steady gray
            local inactive_idle = child({ status = "idle", is_current_view = false })
            assert.are.equal("PiSessionsListIdle", SessionList.dot_hl(inactive_idle, 0))
            assert.are.equal("PiSessionsListIdle", SessionList.dot_hl(inactive_idle, 1))

            -- 5. active error -> steady red
            local active_err = child({ status = "idle", is_current_view = true, error = true })
            assert.are.equal("PiSessionsListError", SessionList.dot_hl(active_err, 0))
            assert.are.equal("PiSessionsListError", SessionList.dot_hl(active_err, 1))

            -- 6. inactive error -> blink red
            local inactive_err = child({ status = "idle", is_current_view = false, error = true })
            assert.are.equal("PiSessionsListError", SessionList.dot_hl(inactive_err, 0))
            assert.are.equal("PiSessionsListDotDim", SessionList.dot_hl(inactive_err, 1))
        end)
    end)

    describe("spinner_frame", function()
        it("cycles through the braille frames", function()
            local seen = {}
            local count = 0
            for tick = 0, 19 do
                local frame = SessionList.spinner_frame(tick)
                if not seen[frame] then
                    seen[frame] = true
                    count = count + 1
                end
            end
            assert.are.equal(10, count)
            assert.are.equal(SessionList.spinner_frame(0), SessionList.spinner_frame(10))
            assert.are.equal(SessionList.spinner_frame(1), SessionList.spinner_frame(11))
        end)
    end)

    describe("build_rows", function()
        it("derives title_generating from the generating_of callback", function()
            local sessions = {
                fake_session({ tab = 1 }),
                fake_session({ tab = 2 }),
            }
            local rows = SessionList.build_rows(
                sessions,
                function()
                    return 0
                end,
                function()
                    return "name"
                end,
                nil,
                function(session)
                    return session.tab == 1
                end
            )
            assert.is_true(rows[1].title_generating)
            assert.is_false(rows[2].title_generating)
        end)
    end)

    describe("format_line", function()
        it("puts the dot at the left edge and the name right after it", function()
            local row = { tab = 1, status = "idle", attention = 0, name = "fix login" }
            local line, chunks = SessionList.format_line(row, 0)
            assert.are.equal("  ● fix login", line)
            assert.are.equal(2, #chunks)
            assert.are.equal(2, chunks[1][1]) -- two-cell left margin before the dot
            assert.are.equal("●", line:sub(chunks[1][1] + 1, chunks[1][2]))
            assert.are.equal(2 + #"●" + 1, chunks[2][1])
            assert.are.equal("Normal", chunks[2][3])
        end)

        it("renders a pending placeholder when the name is unknown", function()
            local _, chunks = SessionList.format_line({ tab = 1, status = "idle", attention = 0, name = nil }, 0)
            assert.are.equal("PiSessionsListPending", chunks[2][3])
        end)

        it("animates the row while a title is being generated", function()
            local row = { tab = 1, status = "idle", attention = 0, name = nil, title_generating = true }
            local line, chunks = SessionList.format_line(row, 0)
            assert.are.equal("  ● ⠋ …", line)
            assert.are.equal(3, #chunks)
            -- dot, spinner, pending name
            assert.are.equal("PiSessionsListSpinner", chunks[2][3])
            assert.are.equal("⠋", line:sub(chunks[2][1] + 1, chunks[2][2]))
            assert.are.equal("PiSessionsListPending", chunks[3][3])
            -- a later tick advances the frame, keeping the same line length
            local line2, chunks2 = SessionList.format_line(row, 3)
            assert.are.equal("⠸", line2:sub(chunks2[2][1] + 1, chunks2[2][2]))
            assert.are.equal(#line, #line2)
        end)

        it("animates an (unnamed) label while the title generates", function()
            local row = { tab = 1, status = "idle", attention = 0, name = "(unnamed)", title_generating = true }
            local line, chunks = SessionList.format_line(row, 0)
            assert.are.equal("  ● ⠋ (unnamed)", line)
            assert.are.equal(3, #chunks)
            assert.are.equal("PiSessionsListSpinner", chunks[2][3])
        end)

        it("drops the spinner the moment a real name shows", function()
            -- The generated title arrives via session_info_changed while the
            -- "generating" status may still be set for a tick; the label must
            -- not flicker spinner + title twice.
            local row = { tab = 1, status = "idle", attention = 0, name = "fix login", title_generating = true }
            local line, chunks = SessionList.format_line(row, 0)
            assert.are.equal("  ● fix login", line)
            assert.are.equal(2, #chunks)
        end)

        it("is static when the row is not generating", function()
            local line, chunks = SessionList.format_line(
                { tab = 1, status = "idle", attention = 0, name = nil, title_generating = false },
                7
            )
            assert.are.equal("  ● …", line)
            assert.are.equal(2, #chunks)
        end)

        it("colors the dot by status and tick", function()
            local _, chunks = SessionList.format_line({ tab = 1, status = "busy", attention = 0, name = "x" }, 0)
            assert.are.equal("PiSessionsListBusy", chunks[1][3])
            local _, chunks1 = SessionList.format_line({ tab = 1, status = "busy", attention = 0, name = "x" }, 1)
            assert.are.equal("PiSessionsListDotDim", chunks1[1][3])
        end)

        it("produces byte ranges valid for extmarks", function()
            local row = { tab = 12, status = "busy", attention = 1, name = "námé" }
            local line, chunks = SessionList.format_line(row, 0)

            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
            local ns = vim.api.nvim_create_namespace("pi-sessions-test")
            for _, chunk in ipairs(chunks) do
                -- Throws on an out-of-range byte index, so this validates ranges.
                vim.api.nvim_buf_set_extmark(buf, ns, 0, chunk[1], { end_col = chunk[2], hl_group = chunk[3] })
            end
            local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
            assert.are.equal(#chunks, #marks)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end)

        it("formats a sub-session child row up to the model without trailing icons", function()
            local row = {
                depth = 1,
                status = "idle",
                name = "integration",
                subtitle = "gemini-3.8-flash-high",
            }
            local line, chunks = SessionList.format_line(row, 0)
            assert.are.equal("  └─ ● integration · gemini-3.8-flash-high", line)
            assert.are.equal(2, #chunks)
            assert.are.equal("●", line:sub(chunks[1][1] + 1, chunks[1][2]))
            assert.are.equal("integration · gemini-3.8-flash-high", line:sub(chunks[2][1] + 1, chunks[2][2]))
        end)

        it("swaps the dot for the ask glyph on a session blocked on a questionnaire", function()
            local row = { tab = 1, status = "busy", attention = 1, ask = 1, name = "fix login" }
            assert.are.equal("  󰆆 fix login", (SessionList.format_line(row, 0)))
            assert.are.equal("󰆆", SessionList.status_glyph(row))
            local _, chunks = SessionList.format_line(row, 0)
            -- The glyph keeps the dot's slot and colour chunk, so the
            -- current-tab marker anchor (marker_col / marker_len) is unchanged.
            assert.are.equal("󰆆", (SessionList.format_line(row, 0)):sub(chunks[1][1] + 1, chunks[1][2]))
            assert.are.equal("PiSessionsListAsk", chunks[1][3])
            -- Idle, busy and dormant rows keep the plain glyph.
            assert.are.equal("●", SessionList.status_glyph({ status = "idle", attention = 0 }))
            assert.are.equal("◌", SessionList.status_glyph({ status = "exited", dormant = true }))
        end)
    end)

    describe("build_rows", function()
        it("reads the pending count from the session, not from its tab", function()
            local a = fake_session({ tab = 10, streaming = true, verb = "Cooking" })
            local b = fake_session({ tab = 11 })
            local rows = SessionList.build_rows({ a, b }, function(session)
                return session.tab == 11 and 3 or 0
            end, function(session)
                return session.tab == 10 and "alpha" or nil
            end, function(session)
                return session.tab == 11 and { done = true, error = false } or { done = false, error = false }
            end)

            assert.are.equal(2, #rows)
            assert.are.equal("busy", rows[1].status)
            assert.are.equal("alpha", rows[1].name)
            assert.are.equal(0, rows[1].attention)
            assert.are.equal(0, rows[1].ask)
            assert.are.equal("idle", rows[2].status)
            assert.are.equal(3, rows[2].attention)
            -- A plain number means "attention count only": nothing claims the
            -- questionnaire marker.
            assert.are.equal(0, rows[2].ask)
            assert.is_true(rows[2].done)
            assert.is_false(rows[2].error)
            assert.is_false(rows[1].done)
            assert.is_nil(rows[2].name)
        end)

        it("keeps a detached parent's own queue off the tab it is rendered under", function()
            local Sessions = require("pi.sessions.manager")
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            local orig_get_by_id = Sessions.get_by_id
            Manifest.children_of = function()
                return { { _id = "child-a", name = "Alpha", status = "active", parent_id = "parent-uuid", config = {} } }
            end
            -- The parent runs detached (its tab is gone) while the current tab
            -- shows one of its children: the row still reports the parent's
            -- own blocked questionnaire instead of borrowing the tab's state.
            local parent = fake_session({ tab = nil })
            parent.id = "parent-uuid"
            local child = fake_session({ tab = 42 })
            child.view_parent_id = "parent-uuid"
            Sessions.get_by_id = function(id)
                if id == "parent-uuid" then
                    return parent
                end
                return nil
            end

            local rows = SessionList.build_rows({ child }, function(session)
                if session == parent then
                    return { count = 1, ask = 1 }
                end
                return { count = 0, ask = 0 }
            end, function()
                return "Parent chat"
            end)

            Manifest.children_of = orig_children
            Sessions.get_by_id = orig_get_by_id

            assert.are.equal(0, rows[1].depth)
            assert.is_true(rows[1].is_tree_parent)
            assert.are.equal(1, rows[1].attention)
            assert.are.equal(1, rows[1].ask)
            assert.are.equal(0, rows[2].attention)
            assert.are.equal(0, rows[2].ask)
        end)

        it("shows the parent row and all siblings when viewing a child", function()
            local Sessions = require("pi.sessions.manager")
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    { _id = "child-a", name = "Alpha", status = "active", parent_id = "parent-uuid", config = {} },
                    { _id = "child-b", name = "Beta", status = "completed", parent_id = "parent-uuid", config = {} },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            Sessions._register_for_test(parent)

            local child = fake_session({ tab = 42 })
            child.id = "child-a"
            child.view_parent_id = "parent-uuid"

            local rows = SessionList.build_rows({ child }, function()
                return 0
            end, function(s)
                return s.id == "parent-uuid" and "Parent chat" or "child"
            end)

            Manifest.children_of = orig_children
            Sessions._reset()

            assert.are.equal(3, #rows)
            assert.are.equal(0, rows[1].depth)
            assert.are.equal("Parent chat", rows[1].name)
            assert.is_true(rows[1].is_tree_parent)
            assert.is_false(rows[1].is_current_view)
            assert.are.equal(1, rows[2].depth)
            assert.is_true(rows[2].is_current_view)
            assert.are.equal("child-a", rows[2].child_id)
            assert.are.equal(1, rows[3].depth)
            assert.is_false(rows[3].is_current_view)
        end)

        it("hides dormant children from the sessions list by default", function()
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    { _id = "child-live", name = "Live", status = "active", parent_id = "parent-uuid", config = {} },
                    {
                        _id = "child-sleep",
                        name = "Sleeping",
                        status = "dormant",
                        parent_id = "parent-uuid",
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children

            assert.are.equal(2, #rows)
            assert.are.equal("child-live", rows[2].child_id)
        end)

        it("shows hidden sub-sessions when H toggle is on", function()
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    { _id = "child-live", name = "Live", status = "active", parent_id = "parent-uuid", config = {} },
                    {
                        _id = "child-sleep",
                        name = "Sleeping",
                        status = "dormant",
                        parent_id = "parent-uuid",
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            SessionList.toggle_show_hidden_children()
            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)
            SessionList.toggle_show_hidden_children()

            Manifest.children_of = orig_children

            assert.are.equal(3, #rows)
            assert.are.equal("child-sleep", rows[3].child_id)
        end)

        it("h toggle (per-parent) shows hidden children of that parent only", function()
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id == "parent-a" then
                    return {
                        {
                            _id = "child-a-sleep",
                            name = "A sleeping",
                            status = "dormant",
                            parent_id = "parent-a",
                            config = {},
                        },
                    }
                end
                if parent_id == "parent-b" then
                    return {
                        {
                            _id = "child-b-sleep",
                            name = "B sleeping",
                            status = "dormant",
                            parent_id = "parent-b",
                            config = {},
                        },
                    }
                end
                return {}
            end

            local parent_a = fake_session({ tab = 41 })
            parent_a.id = "parent-a"
            local parent_b = fake_session({ tab = 42 })
            parent_b.id = "parent-b"

            SessionList.toggle_show_hidden_children(parent_a)
            local rows = SessionList.build_rows({ parent_a, parent_b }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children

            assert.are.equal(3, #rows)
            assert.are.equal("child-a-sleep", rows[2].child_id)
        end)

        it("hides prior-conversation children after on_parent_new_conversation", function()
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(lineage_id)
                if lineage_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    {
                        _id = "child-old",
                        name = "Old worker",
                        status = "completed",
                        parent_id = "parent-uuid",
                        parent_epoch = 0,
                        config = {},
                    },
                    {
                        _id = "child-new",
                        name = "New worker",
                        status = "active",
                        parent_id = "parent-uuid",
                        parent_epoch = 1,
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            parent.lineage_id = "parent-uuid"
            parent.conversation_epoch = 1

            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children

            assert.are.equal(2, #rows)
            assert.are.equal("child-new", rows[2].child_id)
        end)

        it("keeps cross-epoch active child visible when process is alive", function()
            local Manifest = require("pi.subsessions.manifest")
            local Sessions = require("pi.sessions.manager")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(lineage_id)
                if lineage_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    {
                        _id = "child-cross-epoch",
                        name = "Cross-epoch worker",
                        status = "active",
                        parent_id = "parent-uuid",
                        parent_epoch = 0,
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            parent.lineage_id = "parent-uuid"
            parent.conversation_epoch = 1

            local child_session = fake_session({})
            child_session.id = "child-cross-epoch"
            child_session.parent_id = "parent-uuid"
            Sessions._register_for_test(child_session)

            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children
            Sessions._reset()

            assert.are.equal(2, #rows)
            assert.are.equal("parent-uuid", rows[1].session_id)
            assert.are.equal("child-cross-epoch", rows[2].child_id)
        end)

        it("hides cross-epoch stale active child when process is not alive", function()
            local Manifest = require("pi.subsessions.manifest")
            local Sessions = require("pi.sessions.manager")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(lineage_id)
                if lineage_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    {
                        _id = "child-stale",
                        name = "Stale worker",
                        status = "active",
                        parent_id = "parent-uuid",
                        parent_epoch = 0,
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            parent.lineage_id = "parent-uuid"
            parent.conversation_epoch = 1

            -- Dead process registered in Sessions
            local dead_child = fake_session({ running = false })
            dead_child.id = "child-stale"
            dead_child.parent_id = "parent-uuid"
            Sessions._register_for_test(dead_child)

            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children
            Sessions._reset()

            assert.are.equal(1, #rows)
            assert.are.equal("parent-uuid", rows[1].session_id)
        end)

        it("hides cross-epoch completed child even if process is alive", function()
            local Manifest = require("pi.subsessions.manifest")
            local Sessions = require("pi.sessions.manager")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(lineage_id)
                if lineage_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    {
                        _id = "child-completed",
                        name = "Completed worker",
                        status = "completed",
                        reported = false,
                        parent_id = "parent-uuid",
                        parent_epoch = 0,
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            parent.lineage_id = "parent-uuid"
            parent.conversation_epoch = 1

            local child_session = fake_session({})
            child_session.id = "child-completed"
            child_session.parent_id = "parent-uuid"
            Sessions._register_for_test(child_session)

            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children
            Sessions._reset()

            assert.are.equal(1, #rows)
            assert.are.equal("parent-uuid", rows[1].session_id)
        end)

        it("never blinks green for completed sub-session child rows", function()
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function()
                return {
                    {
                        _id = "child-done",
                        name = "Done child",
                        status = "completed",
                        reported = false,
                        parent_id = "parent-uuid",
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children
            assert.are.equal(2, #rows)
            assert.is_false(rows[2].done)
        end)

        it("hides acknowledged reported children from the list", function()
            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(lineage_id)
                if lineage_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    {
                        _id = "child-reported",
                        name = "Reported child",
                        status = "completed",
                        reported = true,
                        parent_id = "parent-uuid",
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            parent.lineage_id = "parent-uuid"

            SessionList.acknowledge_reported_children(parent)

            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children
            assert.are.equal(1, #rows)
        end)

        it("hides settled agent worker even when child RPC process is running", function()
            local Manifest = require("pi.subsessions.manifest")
            local Sessions = require("pi.sessions.manager")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    {
                        _id = "agent-worker",
                        name = "Worker",
                        status = "completed",
                        reported = true,
                        agent_spawned = true,
                        parent_id = "parent-uuid",
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            parent.lineage_id = "parent-uuid"

            local child_session = fake_session({})
            child_session.id = "agent-worker"
            child_session.parent_id = "parent-uuid"
            Sessions._register_for_test(child_session)

            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children
            Sessions._reset()

            assert.are.equal(1, #rows)
            assert.are.equal("parent-uuid", rows[1].session_id)
        end)

        it("shows agent worker when child RPC process is actively busy", function()
            local Manifest = require("pi.subsessions.manifest")
            local Sessions = require("pi.sessions.manager")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id ~= "parent-uuid" then
                    return {}
                end
                return {
                    {
                        _id = "agent-worker",
                        name = "Worker",
                        status = "completed",
                        reported = true,
                        agent_spawned = true,
                        parent_id = "parent-uuid",
                        config = {},
                    },
                }
            end

            local parent = fake_session({ tab = 42 })
            parent.id = "parent-uuid"
            parent.lineage_id = "parent-uuid"

            local child_session = fake_session({})
            child_session.id = "agent-worker"
            child_session.parent_id = "parent-uuid"
            child_session.chat = nil
            child_session._detached_busy = true
            Sessions._register_for_test(child_session)

            local rows = SessionList.build_rows({ parent }, function()
                return 0
            end, function()
                return "parent"
            end)

            Manifest.children_of = orig_children
            Sessions._reset()

            assert.are.equal(2, #rows)
            assert.are.equal("agent-worker", rows[2].child_id)
        end)
    end)

    describe("name resolution", function()
        it("shows the pending placeholder only until the first answer", function()
            local s = fetchable_session()
            assert.is_nil(SessionList._name_of(s))
            SessionList._fetch_name(s)
            assert.are.equal(1, s.send_count)
            assert.is_nil(SessionList._name_of(s)) -- "…" placeholder while in flight
            s.respond({}) -- no sessionName, no sessionFile
            assert.are.equal("(unnamed)", SessionList._name_of(s))
        end)

        it("keeps (unnamed) on screen while an unresolved name is retried", function()
            local s = fetchable_session()
            SessionList._fetch_name(s)
            s.respond({})
            assert.are.equal("(unnamed)", SessionList._name_of(s))

            -- Regression: a retry must not fall back to the pending
            -- placeholder — that alternation was the visible flicker.
            SessionList.on_agent_end(s)
            assert.are.equal(2, s.send_count)
            assert.are.equal("(unnamed)", SessionList._name_of(s))
            s.respond({})
            assert.are.equal("(unnamed)", SessionList._name_of(s))

            -- A name arriving on a later retry replaces (unnamed).
            SessionList.on_agent_end(s)
            s.respond({ sessionName = "my task" })
            assert.are.equal("my task", SessionList._name_of(s))

            -- Resolved non-empty entries are not retried.
            SessionList._fetch_name(s)
            assert.are.equal(3, s.send_count)
        end)

        it("retries unresolved names on message_end and stops once resolved", function()
            local s = fetchable_session()
            SessionList._fetch_name(s)
            s.respond({})
            assert.are.equal("(unnamed)", SessionList._name_of(s))

            -- The backend flushes the session file when the first assistant
            -- message completes; message_end is when the fallback becomes
            -- readable, well before agent_end on long turns.
            SessionList.on_message_end(s)
            assert.are.equal(2, s.send_count)
            s.respond({ sessionName = "named mid-turn" })
            assert.are.equal("named mid-turn", SessionList._name_of(s))

            -- Resolved entries make message_end a no-op.
            SessionList.on_message_end(s)
            assert.are.equal(2, s.send_count)
        end)

        it("keeps at most one retry of an unresolved name in flight", function()
            local s = fetchable_session()
            SessionList._fetch_name(s)
            s.respond({})

            SessionList.on_message_end(s) -- retry goes out
            SessionList.on_message_end(s) -- skipped while the retry is in flight
            SessionList.on_agent_end(s) -- same: one in flight at a time
            assert.are.equal(2, s.send_count)

            s.respond({})
            SessionList.on_message_end(s) -- next event may retry again
            assert.are.equal(3, s.send_count)
        end)

        it("does not clobber a name set by session_info_changed mid-fetch", function()
            -- First fetch in flight when a rename arrives.
            local s = fetchable_session()
            SessionList._fetch_name(s)
            SessionList.on_session_info_changed(s, "renamed")
            s.respond({}) -- stale empty answer must not win
            assert.are.equal("renamed", SessionList._name_of(s))

            -- Same for an in-flight retry of an empty entry.
            local s2 = fetchable_session()
            SessionList._fetch_name(s2)
            s2.respond({})
            SessionList.on_message_end(s2) -- retry in flight
            SessionList.on_session_info_changed(s2, "renamed too")
            s2.respond({}) -- stale empty answer must not win
            assert.are.equal("renamed too", SessionList._name_of(s2))
        end)

        it("does not re-fetch resolved names on redraws", function()
            local s = fetchable_session()
            local real_manager = package.loaded["pi.sessions.manager"]
            package.loaded["pi.sessions.manager"] = {
                list = function()
                    return { s }
                end,
                get = function()
                    return nil
                end,
            }
            local ok, err = pcall(function()
                SessionList.open() -- initial render kicks off the first fetch
                assert.are.equal(1, s.send_count)
                s.respond({}) -- also pumps the refresh the response schedules
                assert.are.equal("(unnamed)", SessionList._name_of(s))
                assert.are.equal(1, s.send_count)

                SessionList.request_refresh()
                vim.wait(100, function()
                    return false
                end)
                assert.are.equal(1, s.send_count) -- redraw is not a retry trigger

                local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
                assert.are.equal("  ● (unnamed)", lines[1])
            end)
            package.loaded["pi.sessions.manager"] = real_manager
            if not ok then
                error(err)
            end
        end)
    end)

    it("suppresses the first-message fallback while a title generates", function()
        -- Session file with a first user message: the fallback label.
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        local file = dir .. "/session.jsonl"
        local f = io.open(file, "w")
        f:write('{"type":"session","id":"s","timestamp":"2026-08-26T00:00:00.000Z","cwd":"/tmp"}\n')
        f:write(
            '{"type":"message","id":"m","parentId":null,"timestamp":"2026-08-26T00:00:00.000Z","message":{"role":"user","content":"fix the login redirect"}}\n'
        )
        f:close()

        local s = fetchable_session()
        SessionList._fetch_name(s)
        s.respond({ sessionFile = file })
        local fallback = SessionList._name_of(s)
        assert.are.equal("fix the login redirect", fallback)

        -- While the backend generates a title, the row stays on the
        -- provisional label: one visible change ((unnamed) → title),
        -- not fallback → title.
        s.chat.extension_status = function()
            return "generating"
        end
        assert.are.equal("(unnamed)", SessionList._name_of(s))
        s.chat.extension_status = fake_session().chat.extension_status
        assert.are.equal("fix the login redirect", SessionList._name_of(s))
        vim.fn.delete(dir, "rf")
    end)

    it("keeps a resolved name while a title generates", function()
        local s = fetchable_session()
        SessionList._fetch_name(s)
        s.respond({ sessionName = "user set" })
        s.chat.extension_status = function()
            return "generating"
        end
        assert.are.equal("user set", SessionList._name_of(s))
    end)

    describe("rename", function()
        --- Fake session capturing every outgoing RPC request; the
        --- set_session_name response callback is held in `rename_cb`.
        local function renamable_session(opts)
            local s = fake_session(opts)
            s.sent = {}
            s.rpc.send = function(_, req, cb)
                table.insert(s.sent, req)
                if req.type == "set_session_name" then
                    s.rename_cb = cb
                end
                return true
            end
            return s
        end

        local function last_request(s, type_)
            for i = #s.sent, 1, -1 do
                if s.sent[i].type == type_ then
                    return s.sent[i]
                end
            end
            return nil
        end

        local function press_key(key)
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "x", false)
        end

        --- Run fn with the session manager, Dialog.input, and Notify stubbed.
        --- The dialog answers `answer` immediately; fn receives the captured
        --- dialog option tables and notification list.
        local function with_stubs(sessions, answer, fn)
            local real_manager = package.loaded["pi.sessions.manager"]
            local real_dialog = package.loaded["pi.ui.dialog"]
            local real_notify = package.loaded["pi.notify"]
            local dialog_calls = {}
            local notifications = {}
            package.loaded["pi.sessions.manager"] = {
                list = function()
                    return sessions
                end,
                get = function()
                    return nil
                end,
            }
            package.loaded["pi.ui.dialog"] = {
                input = function(opts, cb)
                    table.insert(dialog_calls, opts)
                    cb(answer)
                end,
            }
            package.loaded["pi.notify"] = {
                warn = function(msg)
                    table.insert(notifications, { "warn", msg })
                end,
                error = function(msg)
                    table.insert(notifications, { "error", msg })
                end,
                info = function(msg)
                    table.insert(notifications, { "info", msg })
                end,
            }
            local ok, err = pcall(fn, dialog_calls, notifications)
            package.loaded["pi.sessions.manager"] = real_manager
            package.loaded["pi.ui.dialog"] = real_dialog
            package.loaded["pi.notify"] = real_notify
            if not ok then
                error(err)
            end
        end

        it("sends set_session_name for the session under the cursor", function()
            local s = renamable_session({ tab = vim.api.nvim_get_current_tabpage() })
            with_stubs({ s }, "new name", function(dialog_calls)
                SessionList.open()
                press_key("r")
                assert.are.equal(1, #dialog_calls)
                assert.are.equal("", dialog_calls[1].default) -- unnamed: nothing to prefill
                local req = last_request(s, "set_session_name")
                assert.is_not_nil(req)
                assert.are.equal("new name", req.name)
            end)
        end)

        it("prefills the input with the current backend name", function()
            local s = renamable_session({ tab = vim.api.nvim_get_current_tabpage() })
            SessionList.on_session_info_changed(s, "old name")
            with_stubs({ s }, "new name", function(dialog_calls)
                SessionList.open()
                press_key("r")
                assert.are.equal("old name", dialog_calls[1].default)
            end)
        end)

        it("does nothing when the input is cancelled or emptied", function()
            local s = renamable_session({ tab = vim.api.nvim_get_current_tabpage() })
            with_stubs({ s }, nil, function()
                SessionList.open()
                press_key("r")
                assert.is_nil(last_request(s, "set_session_name"))
            end)
            local s2 = renamable_session({ tab = vim.api.nvim_get_current_tabpage() })
            with_stubs({ s2 }, "", function()
                press_key("r")
                assert.is_nil(last_request(s2, "set_session_name"))
            end)
        end)

        it("refuses to rename a session whose process exited", function()
            local s = renamable_session({ running = false, tab = vim.api.nvim_get_current_tabpage() })
            with_stubs({ s }, "new name", function(dialog_calls, notifications)
                SessionList.open()
                press_key("r")
                assert.are.equal(0, #dialog_calls)
                assert.is_nil(last_request(s, "set_session_name"))
                assert.are.equal("warn", notifications[1][1])
            end)
        end)

        it("reports an RPC failure via Notify.error", function()
            local s = renamable_session({ tab = vim.api.nvim_get_current_tabpage() })
            with_stubs({ s }, "new name", function(_, notifications)
                SessionList.open()
                press_key("r")
                assert.is_not_nil(last_request(s, "set_session_name"))
                s.rename_cb({ success = false, error = "Session name cannot be empty" })
                vim.wait(100, function()
                    return false
                end)
                assert.are.equal("error", notifications[1][1])
                assert.is_truthy(notifications[1][2]:find("Session name cannot be empty", 1, true))
            end)
        end)

        it("stays silent on success; the row updates via session_info_changed", function()
            local s = renamable_session({ tab = vim.api.nvim_get_current_tabpage() })
            with_stubs({ s }, "new name", function(_, notifications)
                SessionList.open()
                press_key("r")
                s.rename_cb({ success = true })
                -- The backend emits session_info_changed, which updates the row.
                SessionList.on_session_info_changed(s, "new name")
                vim.wait(100, function()
                    return false
                end)
                assert.are.equal(0, #notifications)
                assert.are.equal("new name", SessionList._name_of(s))
            end)
        end)

        it("R drops cached names and re-fetches", function()
            local s = fetchable_session({ tab = vim.api.nvim_get_current_tabpage() })
            with_stubs({ s }, nil, function()
                SessionList.open()
                assert.are.equal(1, s.send_count)
                s.respond({})
                assert.are.equal("(unnamed)", SessionList._name_of(s))
                press_key("R")
                assert.are.equal(2, s.send_count)
            end)
        end)
    end)

    describe("current-tab marker", function()
        --- Run fn with the manager stubbed to a single session and the list
        --- open in the current tab.
        local function with_list_session(session, fn)
            local real_manager = package.loaded["pi.sessions.manager"]
            package.loaded["pi.sessions.manager"] = {
                list = function()
                    return { session }
                end,
                get = function()
                    return nil
                end,
            }
            local ok, err = pcall(function()
                SessionList.open()
                fn()
            end)
            package.loaded["pi.sessions.manager"] = real_manager
            if not ok then
                error(err)
            end
        end

        ---@param win integer
        local function marker_match(win)
            for _, m in ipairs(vim.fn.getmatches(win)) do
                if m.group == "PiSessionsListCurrent" then
                    return m
                end
            end
            return nil
        end

        --- Highlight group of the dot extmark on a line of the list buffer.
        ---@param bufnr integer
        ---@param lnum integer 1-based
        local function dot_extmark_hl(bufnr, lnum)
            local ns = vim.api.nvim_create_namespace("pi-sessions-list")
            local marks = vim.api.nvim_buf_get_extmarks(
                bufnr,
                ns,
                { lnum - 1, 0 },
                { lnum - 1, -1 },
                { details = true }
            )
            assert.are.equal(2, #marks) -- dot + name
            return marks[1][4].hl_group
        end

        it("is steady while the current session is idle", function()
            local s = fetchable_session({ tab = vim.api.nvim_get_current_tabpage() })
            with_list_session(s, function()
                local win = vim.api.nvim_get_current_win()
                SessionList._set_blink_tick(0)
                SessionList._render()
                assert.is_not_nil(marker_match(win))
                SessionList._set_blink_tick(1)
                SessionList._render()
                assert.is_not_nil(marker_match(win))
            end)
        end)

        it("blinks while the current session is busy, keeping the agent color", function()
            local s = fetchable_session({ tab = vim.api.nvim_get_current_tabpage(), streaming = true })
            with_list_session(s, function()
                local win = vim.api.nvim_get_current_win()
                local bufnr = vim.api.nvim_win_get_buf(win)

                -- On phase: the marker covers the dot in the agent color;
                -- the busy yellow never shows for the current session.
                SessionList._set_blink_tick(0)
                SessionList._render()
                local m = marker_match(win)
                assert.is_not_nil(m)
                assert.same({ 1, 3, 3 }, m.pos1)
                assert.are.equal("PiSessionsListBusy", dot_extmark_hl(bufnr, 1))

                -- Off phase: no marker; the dot falls through to the dim
                -- buffer-level color (same rhythm as other blinking dots).
                SessionList._set_blink_tick(1)
                SessionList._render()
                assert.is_nil(marker_match(win))
                assert.are.equal("PiSessionsListDotDim", dot_extmark_hl(bufnr, 1))
            end)
        end)

        it("blinks the current marker for an active busy sub-session", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local parent = fetchable_session({ tab = tab })
            parent.id = "parent-id"
            local child = fetchable_session({ tab = tab, streaming = true })
            child.id = "child-id"
            child.view_parent_id = "parent-id"

            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id ~= "parent-id" then
                    return {}
                end
                return {
                    {
                        _id = "child-id",
                        name = "Child task",
                        status = "active",
                        parent_id = "parent-id",
                        config = {},
                    },
                }
            end

            local real_manager = package.loaded["pi.sessions.manager"]
            package.loaded["pi.sessions.manager"] = {
                list = function()
                    return { child }
                end,
                get_by_id = function(id)
                    if id == "parent-id" then
                        return parent
                    end
                    if id == "child-id" then
                        return child
                    end
                end,
                get = function()
                    return nil
                end,
            }

            local ok, err = pcall(function()
                SessionList.open()
                local win = vim.api.nvim_get_current_win()
                SessionList._set_blink_tick(0)
                SessionList._render()
                assert.is_not_nil(marker_match(win))
                SessionList._set_blink_tick(1)
                SessionList._render()
                assert.is_nil(marker_match(win))
            end)

            package.loaded["pi.sessions.manager"] = real_manager
            Manifest.children_of = orig_children
            pcall(SessionList.close)
            SessionList._reset()
            if not ok then
                error(err)
            end
        end)

        it("keeps the current marker steady for an active idle sub-session", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local parent = fetchable_session({ tab = tab })
            parent.id = "parent-id"
            local child = fetchable_session({ tab = tab })
            child.id = "child-id"
            child.view_parent_id = "parent-id"

            local Manifest = require("pi.subsessions.manifest")
            local orig_children = Manifest.children_of
            Manifest.children_of = function(parent_id)
                if parent_id ~= "parent-id" then
                    return {}
                end
                return {
                    {
                        _id = "child-id",
                        name = "Child task",
                        status = "active",
                        parent_id = "parent-id",
                        config = {},
                    },
                }
            end

            local real_manager = package.loaded["pi.sessions.manager"]
            package.loaded["pi.sessions.manager"] = {
                list = function()
                    return { child }
                end,
                get_by_id = function(id)
                    if id == "parent-id" then
                        return parent
                    end
                    if id == "child-id" then
                        return child
                    end
                end,
                get = function()
                    return nil
                end,
            }

            local ok, err = pcall(function()
                SessionList.open()
                SessionList._set_blink_tick(0)
                SessionList._render()
                local win = vim.api.nvim_get_current_win()
                local m = marker_match(win)
                assert.is_not_nil(m, "expected current-tab marker on child row")
                assert.are.equal(2, m.pos1[1], "marker should be on the child row (line 2)")
                assert.is_true(m.pos1[2] > 2, "child row dot is indented past the parent column")
                SessionList._set_blink_tick(1)
                SessionList._render()
                assert.is_not_nil(marker_match(win), "idle active child keeps a steady blue marker")
            end)

            package.loaded["pi.sessions.manager"] = real_manager
            Manifest.children_of = orig_children
            pcall(SessionList.close)
            SessionList._reset()
            if not ok then
                error(err)
            end
        end)
    end)

    describe("open / render / toggle", function()
        it("opens a window on the shared list buffer with a placeholder", function()
            SessionList.open()
            assert.are.equal(Ft.sessions, vim.bo.filetype)
            assert.is_false(vim.bo.modifiable)
            local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
            assert.same({ "  (no active sessions)" }, lines)
        end)

        it("toggle closes and reopens the list", function()
            SessionList.open()
            local bufnr = vim.api.nvim_get_current_buf()
            SessionList.toggle() -- close
            assert.is_not.equal(bufnr, vim.api.nvim_get_current_buf())
            SessionList.toggle() -- reopen
            assert.are.equal(bufnr, vim.api.nvim_get_current_buf())
        end)

        it("opening twice focuses the existing window, not a duplicate", function()
            SessionList.open()
            local win = vim.api.nvim_get_current_win()
            SessionList.open()
            assert.are.equal(win, vim.api.nvim_get_current_win())
        end)

        it("float layout opens a floating window", function()
            local Config = require("pi.config")
            local saved = Config.options.layout.default
            Config.options.layout.default = "float"
            SessionList.open()
            local cfg = vim.api.nvim_win_get_config(vim.api.nvim_get_current_win())
            assert.are.equal("editor", cfg.relative)
            Config.options.layout.default = saved
        end)

        it("sessions_list.mode overrides the chat/default layout", function()
            local Config = require("pi.config")
            local saved_mode = Config.options.sessions_list.mode
            local saved_default = Config.options.layout.default

            Config.options.sessions_list.mode = "float"
            Config.options.layout.default = "side"
            SessionList.open()
            assert.are.equal("editor", vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative)
            SessionList.close()

            Config.options.sessions_list.mode = "side"
            Config.options.layout.default = "float"
            SessionList.open()
            assert.are.equal("", vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative)

            Config.options.sessions_list.mode = saved_mode
            Config.options.layout.default = saved_default
        end)

        it("claims the left sidebar while open and releases it on close", function()
            local Config = require("pi.config")
            local saved_mode = Config.options.sessions_list.mode
            local saved_position = Config.options.sessions_list.position
            Config.options.sessions_list.mode = "side"
            Config.options.sessions_list.position = "left"
            local tab = vim.api.nvim_get_current_tabpage()

            local function panel_keys()
                local keys = {}
                for _, p in ipairs(Sidebar.panels(tab, "left")) do
                    keys[#keys + 1] = p.key
                end
                return keys
            end

            SessionList.open()
            local open_keys = panel_keys()
            SessionList.close()
            local closed_keys = panel_keys()

            -- Restore before asserting so a failure cannot leak config into
            -- the following tests.
            Config.options.sessions_list.mode = saved_mode
            Config.options.sessions_list.position = saved_position

            assert.is_true(vim.tbl_contains(open_keys, "sessions"), "open list must claim the left sidebar edge")
            assert.is_false(vim.tbl_contains(closed_keys, "sessions"), "closed list must release the edge")
        end)
    end)
end)
