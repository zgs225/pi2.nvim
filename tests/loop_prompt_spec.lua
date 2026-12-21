-- Unit tests for pi.loop_prompt — per-round resolution of the default loop
-- prompt (project .pi/loop.md > user <agent_dir>/loop.md > builtin).
--
-- Hermetic: every file lives under a `vim.fn.tempname()` root, the agent
-- directory is pinned with `_set_agent_dir`, and config/env overrides are
-- restored after each test. The real `~/.pi` tree is never touched.

local LoopPrompt = require("pi.loop_prompt")
local Config = require("pi.config")

local uv = vim.uv or vim.loop
local BOM = "\239\187\191"

local warnings = {}
local original_notify
local notify_stubbed = false

local function clear_warnings()
    warnings = {}
end

local function install_notify_stub()
    warnings = {}
    original_notify = package.loaded["pi.notify"]
    notify_stubbed = true
    package.loaded["pi.notify"] = {
        warn = function(message)
            warnings[#warnings + 1] = message
        end,
    }
end

local function restore_notify_stub()
    if notify_stubbed then
        package.loaded["pi.notify"] = original_notify
        original_notify = nil
        notify_stubbed = false
    end
end

---@param path string
---@param body string
local function write_file(path, body)
    local dir = path:match("^(.*)/[^/]+$")
    if dir then
        vim.fn.mkdir(dir, "p")
    end
    local fd = assert(uv.fs_open(path, "w", 420))
    local offset = 0
    while offset < #body do
        local written = uv.fs_write(fd, body:sub(offset + 1), offset)
        assert(type(written) == "number" and written > 0, "failed to write " .. path)
        offset = offset + written
    end
    assert(uv.fs_close(fd))
end

---@param fragment string
---@return boolean
local function has_warning(fragment)
    for _, message in ipairs(warnings) do
        if message:find(fragment, 1, true) then
            return true
        end
    end
    return false
end

describe("pi.loop_prompt", function()
    local root
    local agent_dir
    local cwd
    local saved_config_agent_dir
    local saved_env_agent_dir
    local saved_home
    local saved_cwd

    local function project_file()
        return cwd .. "/.pi/loop.md"
    end

    local function user_file()
        return agent_dir .. "/loop.md"
    end

    before_each(function()
        LoopPrompt._reset()
        saved_config_agent_dir = Config.options.agent_dir
        saved_env_agent_dir = vim.env.PI_CODING_AGENT_DIR
        saved_home = vim.env.HOME
        saved_cwd = vim.fn.getcwd()
        Config.options.agent_dir = nil
        vim.env.PI_CODING_AGENT_DIR = nil
        install_notify_stub()
        local root_path = vim.fn.tempname()
        vim.fn.mkdir(root_path, "p")
        root = uv.fs_realpath(root_path) or root_path
        agent_dir = root .. "/agent"
        cwd = root .. "/project"
        vim.fn.mkdir(agent_dir, "p")
        vim.fn.mkdir(cwd, "p")
        LoopPrompt._set_agent_dir(agent_dir)
        clear_warnings()
    end)

    after_each(function()
        LoopPrompt._reset()
        restore_notify_stub()
        Config.options.agent_dir = saved_config_agent_dir
        vim.env.PI_CODING_AGENT_DIR = saved_env_agent_dir
        vim.env.HOME = saved_home
        if saved_cwd and vim.fn.getcwd() ~= saved_cwd then
            pcall(vim.fn.chdir, saved_cwd)
        end
        if root then
            vim.fn.delete(root, "rf")
        end
        clear_warnings()
    end)

    describe("builtin fallback and constants", function()
        it("exposes the byte limit and builtin prompt", function()
            assert.are.equal(25000, LoopPrompt.MAX_BYTES)
            assert.are.equal(
                "Continue the current task. Check for remaining work and make progress; if the task is complete, report that clearly.",
                LoopPrompt.BUILTIN
            )
        end)

        it("returns the builtin prompt when neither override exists", function()
            local result = LoopPrompt.resolve(cwd)
            assert.are.same({ text = LoopPrompt.BUILTIN, source = "builtin" }, result)
            assert.are.equal(0, #warnings)
        end)

        it("returns the builtin prompt for nil, empty and missing cwd paths", function()
            for _, value in ipairs({ false, "", root .. "/missing/nested" }) do
                local arg = value == false and nil or value
                local ok, result = pcall(LoopPrompt.resolve, arg)
                assert.is_true(ok)
                assert.are.equal("builtin", result.source)
                assert.are.equal(LoopPrompt.BUILTIN, result.text)
                assert.is_nil(result.path)
                assert.is_nil(result.truncated)
            end
            assert.are.equal(0, #warnings)
        end)

        it("does not warn for a missing user file even when the agent dir is absent", function()
            LoopPrompt._set_agent_dir(root .. "/missing-agent")
            local ok, result = pcall(LoopPrompt.resolve, nil)
            assert.is_true(ok)
            assert.are.equal("builtin", result.source)
            assert.are.equal(0, #warnings)
        end)
    end)

    describe("precedence", function()
        it("prefers the project file over the user file", function()
            write_file(user_file(), "user prompt")
            write_file(project_file(), "project prompt")
            local result = LoopPrompt.resolve(cwd)
            assert.are.same({
                text = "project prompt",
                source = "project",
                path = project_file(),
            }, result)
            assert.are.equal(0, #warnings)
        end)

        it("uses the user file when the project file is missing", function()
            write_file(user_file(), "user prompt")
            local result = LoopPrompt.resolve(cwd)
            assert.are.same({
                text = "user prompt",
                source = "user",
                path = user_file(),
            }, result)
            assert.are.equal(0, #warnings)
        end)

        it("strips trailing slashes from cwd before looking for .pi/loop.md", function()
            write_file(project_file(), "project prompt")
            local result = LoopPrompt.resolve(cwd .. "///")
            assert.are.equal("project", result.source)
            assert.are.equal(project_file(), result.path)
            assert.are.equal("project prompt", result.text)
        end)

        it("normalizes a relative cwd to an absolute path", function()
            write_file(project_file(), "project prompt")
            vim.fn.chdir(root)
            local result = LoopPrompt.resolve("project//")
            assert.are.equal("project", result.source)
            assert.are.equal(project_file(), result.path)
            assert.are.equal("project prompt", result.text)
        end)
    end)

    describe("silent fallthrough", function()
        it("ignores empty, whitespace-only and BOM-only files without warning", function()
            local variants = { "", " \t\r\n", "\r\n", BOM, BOM .. " \r\n\t" }
            for _, body in ipairs(variants) do
                write_file(project_file(), body)
                local result = LoopPrompt.resolve(cwd)
                assert.are.equal("builtin", result.source)
                assert.are.equal(LoopPrompt.BUILTIN, result.text)
                assert.are.equal(0, #warnings)
            end
        end)

        it("falls through from an empty project file to a valid user file silently", function()
            write_file(user_file(), "user prompt")
            write_file(project_file(), "  \r\n")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("user", result.source)
            assert.are.equal("user prompt", result.text)
            assert.are.equal(0, #warnings)
        end)

        it("never creates .pi/loop.md or the user loop.md", function()
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("builtin", result.source)
            assert.is_nil(uv.fs_stat(cwd .. "/.pi"))
            assert.is_nil(uv.fs_stat(project_file()))
            assert.is_nil(uv.fs_stat(user_file()))
            assert.are.equal(0, #warnings)
        end)
    end)

    describe("bytes handling", function()
        it("strips a leading UTF-8 BOM", function()
            write_file(project_file(), BOM .. "hello")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal("hello", result.text)
            assert.are.equal(0, #warnings)
        end)

        it("trims leading and trailing CRLF and spaces, preserving inner CRLF", function()
            write_file(project_file(), "\r\n  hello\r\nworld  \r\n")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal("hello\r\nworld", result.text)
            assert.are.equal(0, #warnings)
        end)

        it("keeps exactly MAX_BYTES ASCII bytes without truncation", function()
            local content = string.rep("a", LoopPrompt.MAX_BYTES)
            write_file(project_file(), content)
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(content, result.text)
            assert.are.equal(25000, #result.text)
            assert.is_nil(result.truncated)
            assert.are.equal(0, #warnings)
        end)

        it("keeps exactly MAX_BYTES with multi-byte characters without truncation", function()
            local content = string.rep("😀", LoopPrompt.MAX_BYTES / 4)
            assert.are.equal(LoopPrompt.MAX_BYTES, #content)
            write_file(project_file(), content)
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(content, result.text)
            assert.is_nil(result.truncated)
            assert.are.equal(0, #warnings)
        end)
    end)

    describe("truncation", function()
        local cases = {
            { name = "2-byte", char = "é", bytes = 2 },
            { name = "3-byte", char = "€", bytes = 3 },
            { name = "4-byte", char = "😀", bytes = 4 },
        }

        for _, case in ipairs(cases) do
            it("cuts before a " .. case.name .. " character crossing MAX_BYTES", function()
                LoopPrompt._reset()
                LoopPrompt._set_agent_dir(agent_dir)
                clear_warnings()
                local prefix = string.rep("a", LoopPrompt.MAX_BYTES - case.bytes + 1)
                write_file(project_file(), prefix .. case.char .. "tail")
                local result = LoopPrompt.resolve(cwd)
                assert.are.equal("project", result.source)
                assert.are.equal(prefix, result.text)
                assert.is_true(result.truncated)
                assert.are.equal(1, #warnings)
                assert.is_true(has_warning("exceeds"))
            end)

            it("keeps a complete " .. case.name .. " character ending at MAX_BYTES", function()
                LoopPrompt._reset()
                LoopPrompt._set_agent_dir(agent_dir)
                clear_warnings()
                local prefix = string.rep("a", LoopPrompt.MAX_BYTES - case.bytes)
                write_file(project_file(), prefix .. case.char .. "tail")
                local result = LoopPrompt.resolve(cwd)
                assert.are.equal("project", result.source)
                assert.are.equal(prefix .. case.char, result.text)
                assert.are.equal(LoopPrompt.MAX_BYTES, #result.text)
                assert.is_true(result.truncated)
                assert.are.equal(1, #warnings)
            end)
        end

        it("truncates plain ASCII content over the limit", function()
            local content = string.rep("x", LoopPrompt.MAX_BYTES + 100)
            write_file(project_file(), content)
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(string.rep("x", LoopPrompt.MAX_BYTES), result.text)
            assert.is_true(result.truncated)
            assert.are.equal(1, #warnings)
        end)

        it("keeps BOM + exactly MAX_BYTES content bytes without truncation", function()
            local content = string.rep("b", LoopPrompt.MAX_BYTES)
            write_file(project_file(), BOM .. content)
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(content, result.text)
            assert.are.equal(LoopPrompt.MAX_BYTES, #result.text)
            assert.is_nil(result.truncated)
            assert.are.equal(0, #warnings)
        end)

        it("truncates BOM + MAX_BYTES + 1 content bytes to MAX_BYTES", function()
            local content = string.rep("b", LoopPrompt.MAX_BYTES + 1)
            write_file(project_file(), BOM .. content)
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(string.rep("b", LoopPrompt.MAX_BYTES), result.text)
            assert.are.equal(LoopPrompt.MAX_BYTES, #result.text)
            assert.is_true(result.truncated)
            assert.are.equal(1, #warnings)
        end)

        it("does not count 100 leading spaces against the content budget", function()
            local content = string.rep("c", LoopPrompt.MAX_BYTES + 5000)
            write_file(project_file(), string.rep(" ", 100) .. content)
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(string.rep("c", LoopPrompt.MAX_BYTES), result.text)
            assert.are.equal(LoopPrompt.MAX_BYTES, #result.text)
            assert.is_true(result.truncated)
            assert.are.equal(1, #warnings)
        end)

        it("keeps MAX_BYTES content followed only by trailing whitespace", function()
            local content = string.rep("d", LoopPrompt.MAX_BYTES)
            write_file(project_file(), content .. "\r\n  \t\n")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(content, result.text)
            assert.are.equal(LoopPrompt.MAX_BYTES, #result.text)
            assert.is_nil(result.truncated)
            assert.are.equal(0, #warnings)
        end)

        it("truncates when non-whitespace follows trailing spaces past MAX_BYTES", function()
            local content = string.rep("e", LoopPrompt.MAX_BYTES)
            write_file(project_file(), content .. "   \t\n z")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(content, result.text)
            assert.are.equal(LoopPrompt.MAX_BYTES, #result.text)
            assert.is_true(result.truncated)
            assert.are.equal(1, #warnings)
        end)
    end)

    describe("file errors and symlinks", function()
        it("warns and falls through when the project path is a directory", function()
            write_file(user_file(), "user prompt")
            vim.fn.mkdir(project_file(), "p")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("user", result.source)
            assert.are.equal("user prompt", result.text)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning(project_file()))
            assert.is_true(has_warning("not a regular file"))
        end)

        it("warns and falls back to builtin when the user path is a directory", function()
            vim.fn.mkdir(user_file(), "p")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("builtin", result.source)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning(user_file()))
        end)

        it("warns and does not open a FIFO at the project path", function()
            if vim.fn.executable("mkfifo") ~= 1 then
                pending("mkfifo not available")
                return
            end
            write_file(user_file(), "user prompt")
            vim.fn.mkdir(cwd .. "/.pi", "p")
            vim.fn.system({ "mkfifo", project_file() })
            assert.are.equal(0, vim.v.shell_error)
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("user", result.source)
            assert.are.equal("user prompt", result.text)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning("not a regular file"))
        end)

        it("warns and falls back when the user file cannot be opened", function()
            if uv.getuid and uv.getuid() == 0 then
                pending("running as root; chmod 000 is still readable")
                return
            end
            write_file(user_file(), "secret prompt")
            assert(uv.fs_chmod(user_file(), 0))
            local result = LoopPrompt.resolve(cwd)
            assert(uv.fs_chmod(user_file(), 420))
            assert.are.equal("builtin", result.source)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning(user_file()))
        end)

        it("warns and falls through on a non-ENOENT stat error", function()
            write_file(user_file(), "user prompt")
            write_file(cwd .. "/.pi", "not a directory")
            local ok, result = pcall(LoopPrompt.resolve, cwd)
            assert.is_true(ok)
            assert.are.equal("user", result.source)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning(project_file()))
            assert.is_true(has_warning("cannot inspect"))
        end)

        it("accepts a symlink at the user layer", function()
            local target = root .. "/user-target.md"
            write_file(target, "symlinked user prompt")
            assert(uv.fs_symlink(target, user_file()))
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("user", result.source)
            assert.are.equal("symlinked user prompt", result.text)
            assert.are.equal(user_file(), result.path)
            assert.are.equal(0, #warnings)
        end)

        it("rejects a symlink at the project layer and falls through", function()
            local target = root .. "/project-target.md"
            write_file(target, "symlinked project prompt")
            write_file(user_file(), "user prompt")
            vim.fn.mkdir(cwd .. "/.pi", "p")
            assert(uv.fs_symlink(target, project_file()))
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("user", result.source)
            assert.are.equal("user prompt", result.text)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning("symlink"))
        end)

        it("rejects a user symlink whose target is not a regular file", function()
            local target_dir = root .. "/target-dir"
            vim.fn.mkdir(target_dir, "p")
            assert(uv.fs_symlink(target_dir, user_file()))
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("builtin", result.source)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning("not a regular file"))
        end)
    end)

    describe("UTF-8 validation", function()
        local invalid_cases = {
            { name = "a lone continuation byte", bytes = "\128" },
            { name = "an overlong encoding", bytes = "\192\175" },
            { name = "a surrogate code point", bytes = "\237\160\128" },
            { name = "a code point above U+10FFFF", bytes = "\244\144\128\128" },
            { name = "a truncated multi-byte sequence", bytes = "\226\130" },
            { name = "an invalid lead byte", bytes = "\255" },
        }

        for _, case in ipairs(invalid_cases) do
            it("warns and falls through for " .. case.name, function()
                LoopPrompt._reset()
                LoopPrompt._set_agent_dir(agent_dir)
                clear_warnings()
                write_file(user_file(), "user prompt")
                write_file(project_file(), "bad " .. case.bytes .. " prompt")
                local result = LoopPrompt.resolve(cwd)
                assert.are.equal("user", result.source)
                assert.are.equal("user prompt", result.text)
                assert.are.equal(1, #warnings)
                assert.is_true(has_warning("invalid UTF-8"))
            end)
        end

        it("validates only the retained window after truncation", function()
            write_file(project_file(), string.rep("a", LoopPrompt.MAX_BYTES) .. "\255ignored tail")
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("project", result.source)
            assert.are.equal(string.rep("a", LoopPrompt.MAX_BYTES), result.text)
            assert.is_true(result.truncated)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning("exceeds"))
            assert.is_false(has_warning("UTF-8"))
        end)

        it("rejects invalid UTF-8 inside the retained window of a truncated file", function()
            write_file(user_file(), "user prompt")
            write_file(project_file(), string.rep("a", 100) .. "\255" .. string.rep("b", LoopPrompt.MAX_BYTES))
            local result = LoopPrompt.resolve(cwd)
            assert.are.equal("user", result.source)
            assert.is_true(has_warning("invalid UTF-8"))
        end)
    end)

    describe("validator", function()
        it("warns and falls through to the next layer when it rejects a candidate", function()
            write_file(user_file(), "user prompt")
            write_file(project_file(), "  project prompt \r\n")
            local seen = {}
            local result = LoopPrompt.resolve(cwd, function(text)
                seen[#seen + 1] = text
                if text == "project prompt" then
                    return "not allowed"
                end
                return nil
            end)
            assert.are.same({ "project prompt", "user prompt" }, seen)
            assert.are.equal("user", result.source)
            assert.are.equal("user prompt", result.text)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning("not allowed"))
        end)

        it("accepts a candidate when the validator returns nil", function()
            write_file(project_file(), "project prompt")
            local seen = {}
            local result = LoopPrompt.resolve(cwd, function(text)
                seen[#seen + 1] = text
                return nil
            end)
            assert.are.same({ "project prompt" }, seen)
            assert.are.equal("project", result.source)
            assert.are.equal("project prompt", result.text)
            assert.are.equal(0, #warnings)
        end)

        it("does not validate the builtin fallback", function()
            local calls = 0
            local result = LoopPrompt.resolve(cwd, function()
                calls = calls + 1
                return "must not be called"
            end)
            assert.are.equal("builtin", result.source)
            assert.are.equal(LoopPrompt.BUILTIN, result.text)
            assert.are.equal(0, calls)
            assert.are.equal(0, #warnings)
        end)

        it("warns and falls through when the validator throws", function()
            write_file(user_file(), "user prompt")
            write_file(project_file(), "project prompt")
            local result = LoopPrompt.resolve(cwd, function(text)
                if text == "project prompt" then
                    error("validator exploded")
                end
                return nil
            end)
            assert.are.equal("user", result.source)
            assert.are.equal(1, #warnings)
            assert.is_true(has_warning("validator exploded"))
        end)
    end)

    describe("warn-once", function()
        it("dedupes truncation warnings per path+stamp and re-warns after an edit", function()
            write_file(project_file(), string.rep("a", LoopPrompt.MAX_BYTES + 10))
            assert.are.equal("project", LoopPrompt.resolve(cwd).source)
            assert.are.equal("project", LoopPrompt.resolve(cwd).source)
            assert.are.equal(1, #warnings)
            write_file(project_file(), string.rep("a", LoopPrompt.MAX_BYTES + 25))
            assert.are.equal("project", LoopPrompt.resolve(cwd).source)
            assert.are.equal(2, #warnings)
        end)

        it("dedupes invalid UTF-8 warnings and re-warns after an edit", function()
            write_file(project_file(), "bad \255")
            assert.are.equal("builtin", LoopPrompt.resolve(cwd).source)
            assert.are.equal("builtin", LoopPrompt.resolve(cwd).source)
            assert.are.equal(1, #warnings)
            write_file(project_file(), "bad \255 more")
            assert.are.equal("builtin", LoopPrompt.resolve(cwd).source)
            assert.are.equal(2, #warnings)
        end)

        it("dedupes validator warnings and directory warnings", function()
            write_file(project_file(), "project prompt")
            local reject = function()
                return "rejected"
            end
            assert.are.equal("builtin", LoopPrompt.resolve(cwd, reject).source)
            assert.are.equal("builtin", LoopPrompt.resolve(cwd, reject).source)
            assert.are.equal(1, #warnings)
            clear_warnings()
            LoopPrompt._reset()
            LoopPrompt._set_agent_dir(agent_dir)
            vim.fn.delete(project_file())
            vim.fn.mkdir(project_file(), "p")
            assert.are.equal("builtin", LoopPrompt.resolve(cwd).source)
            assert.are.equal("builtin", LoopPrompt.resolve(cwd).source)
            assert.are.equal(1, #warnings)
        end)

        it("_reset clears the warn-once state", function()
            write_file(project_file(), string.rep("a", LoopPrompt.MAX_BYTES + 5))
            assert.are.equal("project", LoopPrompt.resolve(cwd).source)
            assert.are.equal("project", LoopPrompt.resolve(cwd).source)
            assert.are.equal(1, #warnings)
            LoopPrompt._reset()
            LoopPrompt._set_agent_dir(agent_dir)
            assert.are.equal("project", LoopPrompt.resolve(cwd).source)
            assert.are.equal(2, #warnings)
        end)
    end)

    describe("agent directory resolution", function()
        it("prefers the _set_agent_dir override over config and env", function()
            local override_dir = root .. "/override-agent"
            local config_dir = root .. "/config-agent"
            local env_dir = root .. "/env-agent"
            write_file(override_dir .. "/loop.md", "override prompt")
            write_file(config_dir .. "/loop.md", "config prompt")
            write_file(env_dir .. "/loop.md", "env prompt")
            Config.options.agent_dir = config_dir
            vim.env.PI_CODING_AGENT_DIR = env_dir
            LoopPrompt._set_agent_dir(override_dir)
            local result = LoopPrompt.resolve(nil)
            assert.are.equal("override prompt", result.text)
            assert.are.equal("user", result.source)
            assert.are.equal(override_dir .. "/loop.md", result.path)
        end)

        it("_reset clears the override; env answers without config and config wins over env", function()
            local config_dir = root .. "/config-agent"
            local env_dir = root .. "/env-agent"
            write_file(config_dir .. "/loop.md", "config prompt")
            write_file(env_dir .. "/loop.md", "env prompt")
            vim.env.PI_CODING_AGENT_DIR = env_dir
            Config.options.agent_dir = nil
            LoopPrompt._reset()
            local from_env = LoopPrompt.resolve(nil)
            assert.are.equal("env prompt", from_env.text)
            assert.are.equal(env_dir .. "/loop.md", from_env.path)
            Config.options.agent_dir = config_dir
            local from_config = LoopPrompt.resolve(nil)
            assert.are.equal("config prompt", from_config.text)
            assert.are.equal(config_dir .. "/loop.md", from_config.path)
        end)

        it("falls back to ~/.pi/agent when no override, config or env is set", function()
            local home = root .. "/home"
            write_file(home .. "/.pi/agent/loop.md", "home prompt")
            vim.env.HOME = home
            LoopPrompt._reset()
            local result = LoopPrompt.resolve(nil)
            assert.are.equal("home prompt", result.text)
            assert.are.equal("user", result.source)
            assert.are.equal(home .. "/.pi/agent/loop.md", result.path)
        end)

        it("handles a trailing slash on the agent directory", function()
            local dir = root .. "/slash-agent"
            write_file(dir .. "/loop.md", "slash prompt")
            LoopPrompt._set_agent_dir(dir .. "///")
            local result = LoopPrompt.resolve(nil)
            assert.are.equal("slash prompt", result.text)
            assert.are.equal(dir .. "/loop.md", result.path)
        end)
    end)
end)
