-- The frontend-local slash commands — `/new`, `/tree`, `/fork`, `/clone`,
-- `/loop` — are handled by `Chat:_send_message` instead of being sent to the
-- backend. They must still be DISCOVERABLE: each one shows up in the prompt's
-- `/` completion through both the blink.cmp source and the built-in
-- completefunc, with source metadata `local` and a description, and accepting
-- the item inserts the exact bare command text. The same names are deduped
-- against backend commands (a backend entry always wins), which is why `/tree`
-- shows the bundled extension's own entry while `tree.enabled` is on — here the
-- backend cache is empty on purpose, so the local fallback is what is tested.
--
-- The last section proves the round trip: the text the completion inserts is
-- still intercepted locally (the handler runs, the prompt is cleared, nothing
-- reaches the backend). Handlers are stubbed through `package.loaded`, so no
-- session, buffer UI or pi process is created.

local Chat = require("pi.ui.chat")
local Matcher = require("pi.completion")
local Blink = require("pi.completion.blink")
local Omnifunc = require("pi.completion.omnifunc")
local CommandsCache = require("pi.cache.commands")
local Decorators = require("pi.ui.chat.decorators")

local Kinds = vim.lsp.protocol.CompletionItemKind

--- The frontend-local commands in `local_list()` order.
---@type { name: string, description: string }[]
local LOCAL = {
    { name = "new", description = "Start a fresh conversation" },
    { name = "tree", description = "Open the session tree navigator" },
    { name = "fork", description = "Fork a new session from a past user message" },
    { name = "clone", description = "Clone the current branch into a new session" },
    { name = "loop", description = "Start a timed loop (opens a form without arguments)" },
}

--- A fuzzy query that only the named command matches ("l"/"c"/"n"/"t"/"f" are
--- ambiguous: "l" also fuzzes "clone").
---@type table<string, string>
local FUZZY = { new = "ew", tree = "tee", fork = "fk", clone = "cne", loop = "lp" }

local orig_commands_list = CommandsCache.list

describe("frontend-local slash command completion", function()
    before_each(function()
        -- Empty backend cache: every frontend-local command must still show up.
        CommandsCache.list = function()
            return {}
        end
        CommandsCache.invalidate()
    end)

    after_each(function()
        CommandsCache.list = orig_commands_list
        CommandsCache.invalidate()
    end)

    --- Slash-command items the blink source produces for a prompt line.
    ---@param line string
    ---@return table[]
    local function blink(line)
        local result
        Blink.new():get_completions({ line = line, cursor = { 1, #line } }, function(res)
            result = res
        end)
        return result.items
    end

    --- Names returned by the shared matcher, with their item metadata.
    ---@param prefix string
    ---@return table[]
    local function match(prefix)
        local out = {}
        Matcher.complete_commands(prefix, function(cmd, is_fuzzy)
            out[#out + 1] = {
                name = cmd.name,
                source = cmd.source,
                description = cmd.description,
                is_fuzzy = is_fuzzy,
            }
            return { name = cmd.name }
        end)
        return out
    end

    it("lists every frontend-local command with source local and a description", function()
        local expected = {}
        for _, cmd in ipairs(LOCAL) do
            expected[#expected + 1] = {
                name = cmd.name,
                source = "local",
                description = cmd.description,
                is_fuzzy = false,
            }
        end
        assert.same(expected, match(""))
    end)

    it("prefix-matches and fuzzy-matches each command", function()
        for _, cmd in ipairs(LOCAL) do
            assert.same({
                { name = cmd.name, source = "local", description = cmd.description, is_fuzzy = false },
            }, match(cmd.name:sub(1, 3)))
            assert.same({
                { name = cmd.name, source = "local", description = cmd.description, is_fuzzy = true },
            }, match(FUZZY[cmd.name]))
        end
    end)

    it("renders each command as a blink Keyword item with its description", function()
        for _, cmd in ipairs(LOCAL) do
            local text = "/" .. cmd.name
            assert.same({
                {
                    label = text,
                    kind = Kinds.Keyword,
                    insertText = text,
                    filterText = text,
                    textEdit = {
                        newText = text,
                        range = {
                            start = { line = 0, character = 0 },
                            ["end"] = { line = 0, character = #text },
                        },
                    },
                    sortText = "0" .. cmd.name,
                    score_offset = 0,
                    labelDetails = { description = cmd.description },
                },
            }, blink(text))
        end
    end)

    it("inserts the exact bare command text through the blink text edit", function()
        -- A partial query: accepting the item must replace the typed text, not
        -- append to it ("/ne" + accept -> "/new", never "/ne/new").
        local cases = {
            { typed = "/ne", text = "/new" },
            { typed = "/t", text = "/tree" },
            { typed = "/fo", text = "/fork" },
            { typed = "/cl", text = "/clone" },
            { typed = "/lo", text = "/loop" },
        }
        for _, case in ipairs(cases) do
            local item
            for _, candidate in ipairs(blink(case.typed)) do
                if candidate.label == case.text then
                    item = candidate
                end
            end
            assert.is_not_nil(item, "no item for " .. case.typed)
            local range = item.textEdit.range
            local accepted = case.typed:sub(1, range.start.character)
                .. item.textEdit.newText
                .. case.typed:sub(range["end"].character + 1)
            assert.are.equal(case.text, accepted)
        end
    end)

    it("renders each command in the completefunc popup with local source metadata", function()
        for _, cmd in ipairs(LOCAL) do
            local text = "/" .. cmd.name
            assert.same({
                { word = text, kind = "c", menu = "[Pi]", info = "local: " .. cmd.description },
            }, Omnifunc.completefunc(0, text))
        end
    end)

    it("highlights a local command as PiCommand with an empty backend cache", function()
        local buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "/new" })
        local ok, err = pcall(Decorators.update, buf)
        local ns = vim.api.nvim_create_namespace("pi-prompt-decorators")
        local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        if not ok then
            error(err)
        end
        local found
        for _, mark in ipairs(marks) do
            if mark[4].hl_group == "PiCommand" then
                found = mark
            end
        end
        assert.is_not_nil(found, "no PiCommand extmark for /new")
        assert.are.equal(0, found[2])
        assert.are.equal(0, found[3])
        assert.are.equal(#"/new", found[4].end_col)
    end)
end)

describe("frontend-local slash command dispatch", function()
    --- Handlers invoked by `Chat:_send_message`, in order.
    ---@type string[]
    local calls

    --- Modules replaced through `package.loaded`, with their previous value
    --- (nil = not loaded, restoring removes the key again).
    ---@type table<string, any>
    local saved
    ---@type table<string, boolean>
    local stubbed

    --- Replace a module for the duration of one example.
    ---@param name string
    ---@param value table
    local function stub(name, value)
        if not stubbed[name] then
            stubbed[name] = true
            saved[name] = package.loaded[name]
        end
        package.loaded[name] = value
    end

    --- Route every local handler to `calls`.
    local function install_stubs()
        calls = {}
        stub("pi", {
            new_session = function()
                calls[#calls + 1] = "new"
            end,
        })
        stub("pi.tree", {
            open = function()
                calls[#calls + 1] = "tree"
            end,
        })
        stub("pi.fork", {
            fork = function()
                calls[#calls + 1] = "fork"
            end,
            clone = function()
                calls[#calls + 1] = "clone"
            end,
        })
        stub("pi.loop", {
            handle_slash = function(_session, text)
                calls[#calls + 1] = "loop:" .. text
            end,
        })
        stub("pi.ui.loop_form", {
            open = function(opts)
                local session = opts and opts.session
                calls[#calls + 1] = "loop-form:" .. tostring(session and session.id or "nil")
            end,
        })
        stub("pi.sessions.manager", {
            get = function()
                return { id = "fake-session" }
            end,
        })
    end

    --- A chat object with just what `_send_message`'s local branches read.
    ---@param text string
    ---@return table self
    ---@return { cleared: integer, sent: table[] } state
    local function fake_chat(text)
        local state = { cleared = 0, sent = {} }
        local self = {
            _prompt = {
                text = function()
                    return text
                end,
                clear_text = function()
                    state.cleared = state.cleared + 1
                end,
            },
            _attachments = {
                count = function()
                    return 0
                end,
            },
            -- Nothing beyond the local branches exists on this fake self, so a
            -- missed interception fails loudly instead of sending.
            _agent = {
                send = function(...)
                    local send_args = { ... }
                    state.sent[#state.sent + 1] = send_args
                    return true
                end,
            },
        }
        return self, state
    end

    before_each(function()
        saved = {}
        stubbed = {}
        install_stubs()
    end)

    after_each(function()
        for name in pairs(stubbed) do
            package.loaded[name] = saved[name]
        end
    end)

    it("dispatches each completion-inserted command locally, never to the backend", function()
        for _, cmd in ipairs(LOCAL) do
            local text = "/" .. cmd.name
            local expected = cmd.name == "loop" and "loop-form:fake-session" or cmd.name
            calls = {}
            local self, state = fake_chat(text)
            local ok, err = pcall(Chat._send_message, self, nil)
            assert.is_true(ok, "dispatch of " .. text .. " errored: " .. tostring(err))
            assert.same({ expected }, calls)
            assert.are.equal(1, state.cleared)
            assert.same({}, state.sent)
        end
    end)

    it("keeps the established /new whitespace trim and /loop argument form", function()
        calls = {}
        local self, state = fake_chat("  /new  ")
        Chat._send_message(self, nil)
        assert.same({ "new" }, calls)
        assert.are.equal(1, state.cleared)
        assert.same({}, state.sent)

        calls = {}
        local loop_self, loop_state = fake_chat("/loop 5m fix the build")
        Chat._send_message(loop_self, nil)
        assert.same({ "loop:/loop 5m fix the build" }, calls)
        assert.are.equal(1, loop_state.cleared)
        assert.same({}, loop_state.sent)
    end)
end)
