--- Headless unit spec for the GUI observation layer (Gitea #141, D1).
---
--- `gui_lib.lua` is NOT part of the plugin: it lives under
--- `.agents/skills/develop/scripts/` because it is injected into a real GUI
--- instance by absolute path (`:luafile`), never `require`d. This spec is the
--- only place it meets `make test`, so it answers the two questions a headless
--- editor CAN answer:
---
---   1. the API surface is what `GUI.API_COUNT` claims (`gui_harness.sh` compares
---      the same constant, so a drift reddens two gates instead of none), and
---   2. every observer degrades instead of throwing when there is no chat, no
---      popup and no prompt-UI — the state it is loaded in before `:Pi` runs.
---
--- Anything that needs a real floating window, the native pum or key delivery
--- cannot be asserted here and stays in the GUI layer (see `gui_run_template.sh`).

-- Resolve the library from THIS file's location: a hard-coded `/home/...` path
-- breaks on every other checkout and in CI (G23, worktree-safe).
local this_spec = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(this_spec, ":p:h:h")
local LIB = repo_root .. "/.agents/skills/develop/scripts/gui_lib.lua"

--- Load the library the way `:luafile` does: by absolute path, no rtp, no module.
---@return table
local function load_lib()
    assert(vim.uv.fs_stat(LIB) ~= nil, "gui_lib.lua not found at " .. LIB)
    local lib = dofile(LIB)
    assert.are.equal("table", type(lib), "gui_lib.lua must return the GUI table")
    return lib
end

describe("gui_lib", function()
    local GUI
    local saved_agent

    before_each(function()
        saved_agent = vim.env.PI_CODING_AGENT_DIR
        GUI = load_lib()
    end)

    after_each(function()
        vim.env.PI_CODING_AGENT_DIR = saved_agent
        if _G.H == GUI then
            _G.H = nil
        end
    end)

    it("exposes version 1 and a self-consistent API surface", function()
        assert.are.equal(1, GUI.VERSION)
        assert.are.equal("number", type(GUI.API_COUNT))
        assert.are.equal(GUI.API_COUNT, #GUI.api(), GUI.dump(GUI.api()))
        -- Loading the file alone (no explicit setup()) already installed the API:
        -- run scripts rely on `:luafile` being the whole install step.
        assert.are.equal(GUI, _G.GUI)
        assert.are.same({}, GUI.errors(), GUI.dump(GUI.errors()))
    end)

    it("has every api() name resolve to a function, sorted and unique", function()
        local names = GUI.api()
        local seen = {}
        for i, name in ipairs(names) do
            assert.is_nil(seen[name], "duplicate API name: " .. name)
            seen[name] = true
            local group, fn = name:match("^([%w_]+)%.([%w_]+)$")
            assert.is_not_nil(group, "API name is not <group>.<fn>: " .. name)
            -- `gui.` denotes the module-level mechanisms (GUI.setup, GUI.dump, …).
            local owner = group == "gui" and GUI or GUI[group]
            assert.are.equal("table", type(owner), "unknown API group in: " .. name)
            assert.are.equal("function", type(owner[fn]), "API name does not resolve: " .. name)
            if i > 1 then
                assert.is_true(names[i - 1] < name, "api() is not sorted at " .. name)
            end
        end
    end)

    it("loads with no top-level require and no plenary dependency", function()
        local src = table.concat(vim.fn.readfile(LIB), "\n")
        -- A top-level require breaks the one guarantee run scripts depend on:
        -- `:luafile gui_lib.lua` must work BEFORE `:Pi` (i.e. before pi.nvim is
        -- on the runtimepath at all).
        assert.is_nil(src:find("\nrequire(", 1, true), "gui_lib.lua must require lazily, inside pcall")
        assert.is_nil(src:find('require("plenary', 1, true), "gui_lib.lua must not depend on plenary")
    end)

    it("is idempotent: setup() twice changes nothing", function()
        assert.is_true(GUI.setup())
        local before = #GUI.errors()
        assert.is_true(GUI.setup())
        assert.are.equal(before, #GUI.errors(), GUI.dump(GUI.errors()))
        assert.are.equal(GUI, _G.GUI)
    end)

    it("reports no prompt, no menu and no pum in a headless instance", function()
        assert.is_nil(GUI.prompt.buf())
        assert.is_nil(GUI.prompt.win())
        assert.is_nil(GUI.prompt.buf_current_tab())
        assert.is_nil(GUI.prompt.lines())
        assert.are.equal("", GUI.prompt.text())
        assert.is_nil(GUI.prompt.empty())
        assert.are.equal(-1, GUI.prompt.options().bufnr)
        assert.is_false(GUI.prompt.insert(), "startinsert must fail loudly, not pretend")

        assert.is_nil(GUI.menu.lines(), "a menu needs a WINDOW, not just a buffer")
        assert.is_nil(GUI.menu.labels())
        assert.is_nil(GUI.menu.labels_sorted())
        assert.is_nil(GUI.menu.first_is_dir())
        assert.is_nil(GUI.menu.icon_rows())
        assert.are.equal(-1, GUI.menu.codepoint_of("init.lua"))
        local visible = GUI.menu.visible()
        assert.is_false(visible.window)
        assert.is_false(visible.blink)
        assert.is_true(visible.agree)
        assert.are.equal(
            '{"count":0,"first_is_dir":false,"icons":0,"labels":{},"labels_sorted":"","visible":false}',
            GUI.dump(GUI.menu.snapshot())
        )
    end)

    it("reads the native pum as empty rather than absent", function()
        assert.is_false(GUI.pum.visible())
        assert.are.same({}, GUI.pum.items())
        assert.are.equal("{}", GUI.dump(GUI.pum.items()))
        assert.are.same({}, GUI.pum.words())
        assert.are.equal(0, GUI.pum.count_kind("m"))
        -- Vacuous truth is refused: no directory word at all is NOT "all of them
        -- are directories".
        assert.is_false(GUI.pum.all_slash_m())
        assert.is_false(GUI.pum.has_ext(".lua"))
        assert.are.equal(0, GUI.pum.count_kind("f"))
        assert.are.equal("same", GUI.pum.order({}))
        assert.are.equal("i=1 got=<nil> want=@a", GUI.pum.order({ "@a" }))
        assert.are.equal("i=2 got=b want=c", GUI.expect.order({ "a", "b" }, { "a", "c" }))
    end)

    it("counts zero labels and looks up the decorator namespace by name", function()
        local labels = GUI.marks.labels()
        assert.are.same({ total = 0, inline = 0, conceal = 0, both = 0, mentions = 0, texts = {} }, labels)
        assert.are.equal(0, GUI.marks.inline_on(0))
        assert.are.equal(0, GUI.marks.mentions())
        assert.are.same({}, GUI.marks.all())
        -- Pins the namespace NAME, not its id: the decorators create
        -- "pi-prompt-decorators", and -1 must mean "never created".
        local created = vim.api.nvim_get_namespaces()["pi-prompt-decorators"]
        assert.are.equal(created or -1, GUI.marks.ns())
    end)

    it("dumps nested tables as one deterministic line with sorted keys", function()
        local value = { b = 1, a = { z = 2, y = { 3, 4 } }, ["a b"] = true, n = 1.5 }
        local one = GUI.dump(value)
        assert.are.equal(one, GUI.dump(value))
        assert.is_nil(one:find("\n", 1, true), "dump() must stay on one line: " .. one)
        assert.are.equal('{"a":{"y":[3,4],"z":2},"a b":true,"b":1,"n":1.5}', one)
        -- Same table, opposite insertion order: the dump must not depend on it.
        assert.are.equal(GUI.dump({ a = 1, b = 2 }), GUI.dump({ b = 2, a = 1 }))
        assert.are.equal("null", GUI.dump(nil))
        assert.are.equal('"x"', GUI.dump("x"))
        assert.are.equal("true", GUI.dump(true))
        assert.are.equal("{}", GUI.dump({}))
    end)

    it("redraw() answers with a boolean in headless", function()
        assert.are.equal("boolean", type(GUI.redraw()))
    end)

    it("says why a clean environment is not hermetic", function()
        vim.env.PI_CODING_AGENT_DIR = nil
        local hermetic = GUI.env.hermetic()
        assert.is_false(hermetic.ok)
        assert.are.equal("", hermetic.agent)
        assert.are.equal("", GUI.env.agent_dir())
        -- The `why` must NAME the failed check; "not hermetic" alone sends the
        -- reader to the launcher with no idea which knob is missing.
        assert.is_truthy(hermetic.why:find("PI_CODING_AGENT_DIR", 1, true), hermetic.why)
        assert.is_false(GUI.env.hermetic_ok())
        assert.are.equal("string", type(GUI.env.history_dir()))
        assert.are.equal("string", type(GUI.env.draft_path()))
    end)

    it("stops complaining about the agent dir once it is set", function()
        local dir = vim.fn.tempname()
        vim.env.PI_CODING_AGENT_DIR = dir
        assert.are.equal(dir, GUI.env.agent_dir())
        assert.is_nil(GUI.env.hermetic().why:find("PI_CODING_AGENT_DIR", 1, true))
    end)

    it("refuses a real agent dir even when the variable is set", function()
        -- ~/.pi/agent is the user's live session store (G18). Setting the
        -- variable is not isolation; the path has to be a throwaway one.
        vim.env.PI_CODING_AGENT_DIR = vim.fn.expand("~/.pi/agent")
        local hermetic = GUI.env.hermetic()
        assert.is_false(hermetic.ok)
        assert.is_truthy(hermetic.why:find("agent dir not under", 1, true), hermetic.why)
        vim.env.PI_CODING_AGENT_DIR = nil
    end)

    it("records a failed optional require instead of throwing", function()
        local saved_loaded = package.loaded["pi.draft"]
        local saved_preload = package.preload["pi.draft"]
        package.loaded["pi.draft"] = nil
        package.preload["pi.draft"] = function()
            error("boom: pi.draft unavailable")
        end
        local ok, path = pcall(GUI.env.draft_path)
        package.loaded["pi.draft"] = saved_loaded
        package.preload["pi.draft"] = saved_preload

        assert.is_true(ok, "env.draft_path must not throw: " .. tostring(path))
        assert.are.equal("", path)
        assert.is_true(#GUI.errors() > 0, "a degraded observer must record GUI.errors()")
        assert.is_truthy(table.concat(GUI.missing(), ","):find("pi.draft", 1, true))
    end)
end)
