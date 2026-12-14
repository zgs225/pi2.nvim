-- Parallel tool calls — reload coalescing (L1 case 12).
--
-- N concurrent edit/write tool ends in the same tick report changed paths one
-- at a time. reload.on_file_changed must coalesce by canonical path: each
-- unique path reloads once, and `notify` mode emits at most one info and one
-- warn notification per tick listing every path. mode=false does nothing;
-- mode="silent" reloads with zero notifications; reload_buffers is unchanged.

describe("parallel tool calls: reload coalescing", function()
    local Reload
    local Config
    local Notify
    local orig_info
    local orig_warn
    local info_calls
    local warn_calls
    local reload_calls
    local tmpdirs

    before_each(function()
        package.loaded["pi.reload"] = nil
        Reload = require("pi.reload")
        Config = require("pi.config")
        Notify = require("pi.notify")
        Config.setup({ reload = { mode = "notify" } })

        info_calls = {}
        warn_calls = {}
        reload_calls = {}
        tmpdirs = {}

        orig_info = Notify.info
        orig_warn = Notify.warn
        Notify.info = function(msg)
            info_calls[#info_calls + 1] = msg
        end
        Notify.warn = function(msg)
            warn_calls[#warn_calls + 1] = msg
        end

        -- Count each path handed to the real reload_buffers.
        local real_reload_buffers = Reload.reload_buffers
        Reload.reload_buffers = function(paths, cwd)
            for _, p in ipairs(paths) do
                reload_calls[#reload_calls + 1] = p
            end
            return real_reload_buffers(paths, cwd)
        end
    end)

    after_each(function()
        Reload._reset()
        Notify.info = orig_info
        Notify.warn = orig_warn
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            local name = vim.api.nvim_buf_get_name(buf)
            if name:find("pi_parallel_reload_test", 1, true) then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
        end
        for _, dir in ipairs(tmpdirs) do
            pcall(vim.fn.delete, dir, "rf")
        end
        Config.setup({})
    end)

    ---@return string
    local function tmp_dir()
        local dir = vim.fn.resolve(vim.fn.tempname())
        vim.fn.mkdir(dir, "p")
        tmpdirs[#tmpdirs + 1] = dir
        return dir
    end

    ---@param path string
    ---@param content string
    local function write_file(path, content)
        local f = assert(io.open(path, "w"))
        f:write(content)
        f:close()
    end

    ---@param dir string
    ---@param name string
    ---@return string
    local function make_buffered_file(dir, name)
        local path = dir .. "/pi_parallel_reload_test_" .. name
        write_file(path, "original " .. name)
        vim.cmd("silent edit " .. vim.fn.fnameescape(path))
        return vim.uv.fs_realpath(path) or path
    end

    it("reloads a same-tick duplicate path once and notifies once", function()
        local dir = tmp_dir()
        local path = make_buffered_file(dir, "same.txt")
        write_file(path, "changed")

        Reload.on_file_changed(path)
        Reload.on_file_changed(path)
        Reload._flush()

        assert.are.same({ path }, reload_calls)
        assert.are.same({ "Reloaded: " .. path }, info_calls)
        assert.are.same({}, warn_calls)
        local buf = vim.fn.bufnr(path)
        assert.are.equal("changed", vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1])
    end)

    it("dedups the same file reported by relative and absolute paths", function()
        local dir = tmp_dir()
        local path = make_buffered_file(dir, "forms.txt")
        write_file(path, "changed forms")

        Reload.on_file_changed("pi_parallel_reload_test_forms.txt", dir)
        Reload.on_file_changed(path, dir)
        Reload._flush()

        assert.are.equal(1, #reload_calls)
        assert.are.equal(1, #info_calls)
        assert.are.equal("Reloaded: pi_parallel_reload_test_forms.txt", info_calls[1])
        assert.are.same({}, warn_calls)
    end)

    it("combines two different paths into one notification", function()
        local dir = tmp_dir()
        local path_a = make_buffered_file(dir, "a.txt")
        local path_b = make_buffered_file(dir, "b.txt")
        write_file(path_a, "new a")
        write_file(path_b, "new b")

        Reload.on_file_changed(path_a)
        Reload.on_file_changed(path_b)
        Reload._flush()

        assert.are.same({ path_a, path_b }, reload_calls)
        assert.are.equal(1, #info_calls)
        assert.are.equal("Reloaded: " .. path_a .. ", " .. path_b, info_calls[1])
        assert.are.same({}, warn_calls)
        assert.are.equal("new a", vim.api.nvim_buf_get_lines(vim.fn.bufnr(path_a), 0, -1, false)[1])
        assert.are.equal("new b", vim.api.nvim_buf_get_lines(vim.fn.bufnr(path_b), 0, -1, false)[1])
    end)

    it("emits one info and one warn listing reloaded and modified paths", function()
        local dir = tmp_dir()
        local reloaded = make_buffered_file(dir, "reloaded.txt")
        local skipped = make_buffered_file(dir, "skipped.txt")
        -- Make `skipped` a user-modified buffer so reload leaves it alone.
        local skipped_buf = vim.fn.bufnr(skipped)
        vim.api.nvim_buf_set_lines(skipped_buf, 0, -1, false, { "user edit" })
        write_file(reloaded, "from tool")
        write_file(skipped, "from tool too")

        Reload.on_file_changed(reloaded)
        Reload.on_file_changed(skipped)
        Reload._flush()

        assert.are.same({ reloaded, skipped }, reload_calls)
        assert.are.same({ "Reloaded: " .. reloaded }, info_calls)
        assert.are.same({ "Modified (not reloaded): " .. skipped }, warn_calls)
        assert.are.equal("user edit", vim.api.nvim_buf_get_lines(skipped_buf, 0, -1, false)[1])
    end)

    it("does nothing when mode is false", function()
        Config.setup({ reload = { mode = false } })
        local dir = tmp_dir()
        local path = make_buffered_file(dir, "off.txt")
        write_file(path, "changed")

        Reload.on_file_changed(path)
        Reload.on_file_changed(path)
        Reload._flush()

        assert.are.same({}, reload_calls)
        assert.are.same({}, info_calls)
        assert.are.same({}, warn_calls)
        assert.are.equal("original off.txt", vim.api.nvim_buf_get_lines(vim.fn.bufnr(path), 0, -1, false)[1])
    end)

    it("reloads once without notifications when mode is silent", function()
        Config.setup({ reload = { mode = "silent" } })
        local dir = tmp_dir()
        local path = make_buffered_file(dir, "silent.txt")
        write_file(path, "changed silently")

        Reload.on_file_changed(path)
        Reload.on_file_changed(path)
        Reload._flush()

        assert.are.same({ path }, reload_calls)
        assert.are.same({}, info_calls)
        assert.are.same({}, warn_calls)
        assert.are.equal("changed silently", vim.api.nvim_buf_get_lines(vim.fn.bufnr(path), 0, -1, false)[1])
    end)

    it("flushes automatically on the next tick when _flush is not called", function()
        local dir = tmp_dir()
        local path = make_buffered_file(dir, "auto.txt")
        write_file(path, "auto changed")

        Reload.on_file_changed(path)
        Reload.on_file_changed(path)

        assert.is_true(vim.wait(10000, function()
            return #info_calls == 1
        end, 5))
        assert.are.same({ "Reloaded: " .. path }, info_calls)
        assert.are.same({ path }, reload_calls)
    end)
end)
