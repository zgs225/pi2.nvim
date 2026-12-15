-- Parallel tool calls — diff review single-instance guard (L1 case 10).
--
-- A diff review is a global modal (it opens a tab and rewrites vim.go.diffopt).
-- Only one may be open at a time; a second Diff.open while one is open is
-- refused without touching the active review's bookkeeping. Teardown restores
-- diffopt only if it still holds the value this review wrote, so an external
-- change is never clobbered, and it restores the previous tab only when the
-- user is still on the review tab.

describe("parallel tool calls: diff single instance", function()
    local Diff
    local Config
    local tmpdirs
    local base_tab
    local saved_diffopt

    before_each(function()
        package.loaded["pi.ui.diff"] = nil
        Diff = require("pi.ui.diff")
        Config = require("pi.config")
        Config.setup({})
        Diff._reset()
        tmpdirs = {}
        base_tab = vim.api.nvim_get_current_tabpage()
        saved_diffopt = vim.go.diffopt
    end)

    after_each(function()
        -- Close any review/extra tabs left by a failed assertion before resetting.
        for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
            if tab ~= base_tab and vim.api.nvim_tabpage_is_valid(tab) then
                vim.api.nvim_set_current_tabpage(tab)
                pcall(vim.cmd, "tabclose")
            end
        end
        if vim.api.nvim_tabpage_is_valid(base_tab) then
            vim.api.nvim_set_current_tabpage(base_tab)
        end
        for _, buf in ipairs(vim.api.nvim_list_bufs()) do
            local name = vim.api.nvim_buf_get_name(buf)
            if name:find("pi://review", 1, true) or name:find("pi_parallel_diff_test", 1, true) then
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
        end
        for _, dir in ipairs(tmpdirs) do
            pcall(vim.fn.delete, dir, "rf")
        end
        Diff._reset()
        vim.go.diffopt = saved_diffopt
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
    ---@param callback fun(result: string)
    ---@param opts? table
    ---@return boolean opened
    ---@return pi.DialogHandle? handle
    local function open_review(path, content, callback, opts)
        vim.fn.writefile({ "old line" }, path)
        return Diff.open({
            prompt = "write " .. path,
            toolName = "write",
            toolInput = { path = path, content = content },
        }, callback, opts)
    end

    ---@param path string
    ---@return integer
    local function assert_proposed_buf(path)
        local buf = vim.fn.bufnr("pi://review" .. path)
        assert.is_true(buf > 0, "proposed review buffer missing for " .. path)
        return buf
    end

    ---@param path string
    local function reject(path)
        local buf = assert_proposed_buf(path)
        local lhs ---@type string?
        for _, item in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
            if item.desc == "Reject edit" then
                lhs = item.lhs
                break
            end
        end
        assert.is_truthy(lhs, "reject keymap not bound in proposed buffer")
        local wins = vim.fn.win_findbuf(buf)
        assert.is_true(#wins > 0, "proposed buffer must be displayed")
        vim.api.nvim_set_current_win(wins[1])
        vim.api.nvim_feedkeys(lhs --[[@as string]], "x", false)
    end

    ---@param path string
    local function accept_via_write(path)
        local buf = assert_proposed_buf(path)
        local wins = vim.fn.win_findbuf(buf)
        assert.is_true(#wins > 0, "proposed buffer must be displayed")
        vim.api.nvim_set_current_win(wins[1])
        vim.cmd("write")
    end

    it("refuses a second open while a review is open without corrupting the first", function()
        local dir = tmp_dir()
        local path1 = dir .. "/pi_parallel_diff_test_one.txt"
        local path2 = dir .. "/pi_parallel_diff_test_two.txt"
        vim.fn.writefile({ "old two" }, path2)
        local tabs_before = #vim.api.nvim_list_tabpages()
        local result1, result2, result2b

        assert.is_true(open_review(path1, "new one\n", function(res)
            result1 = res
        end))
        assert.is_true(Diff.is_open())
        assert.are.equal(tabs_before + 1, #vim.api.nvim_list_tabpages())

        local opened2 = Diff.open({
            prompt = "write " .. path2,
            toolName = "write",
            toolInput = { path = path2, content = "new two\n" },
        }, function(res)
            result2 = res
        end)
        assert.is_false(opened2)
        assert.is_true(Diff.is_open())
        assert.is_nil(result2)
        assert.are.equal(tabs_before + 1, #vim.api.nvim_list_tabpages())

        reject(path1)
        assert.are.equal("Reject", result1)
        assert.is_false(Diff.is_open())
        assert.is_nil(result2)
        assert.are.equal(tabs_before, #vim.api.nvim_list_tabpages())

        -- The guard is released: a later review opens normally.
        assert.is_true(open_review(path2, "new two\n", function(res)
            result2b = res
        end))
        assert.is_true(Diff.is_open())
        reject(path2)
        assert.are.equal("Reject", result2b)
        assert.is_false(Diff.is_open())
        assert.are.equal(tabs_before, #vim.api.nvim_list_tabpages())
    end)

    it("restores the pre-review diffopt once on close", function()
        local dir = tmp_dir()
        local path = dir .. "/pi_parallel_diff_test_restore.txt"
        local prev = "internal,filler,closeoff"
        vim.go.diffopt = prev

        local result
        assert.is_true(open_review(path, "new content\n", function(res)
            result = res
        end))
        assert.is_true(Diff.is_open())
        assert.are_not.equal(prev, vim.go.diffopt)

        accept_via_write(path)
        assert.is_truthy(result)
        assert.is_false(Diff.is_open())
        assert.are.equal(prev, vim.go.diffopt)
    end)

    it("does not clobber an external diffopt change between open and close", function()
        local dir = tmp_dir()
        local path = dir .. "/pi_parallel_diff_test_external.txt"
        local prev = "internal,filler,closeoff"
        vim.go.diffopt = prev

        local result
        assert.is_true(open_review(path, "external content\n", function(res)
            result = res
        end))
        local external = "internal,context:42"
        vim.go.diffopt = external

        reject(path)
        assert.are.equal("Reject", result)
        assert.is_false(Diff.is_open())
        assert.are.equal(external, vim.go.diffopt)
    end)

    it("keeps the user's tab when the review closes while they are elsewhere", function()
        local dir = tmp_dir()
        local path = dir .. "/pi_parallel_diff_test_tab.txt"
        local observed = false

        assert.is_true(open_review(path, "timeout content\n", function() end, {
            timeout = 50,
            on_timeout = function()
                observed = true
            end,
        }))
        vim.cmd("tabnew")
        local other = vim.api.nvim_get_current_tabpage()

        assert.is_true(vim.wait(10000, function()
            return observed and not Diff.is_open()
        end, 5))
        assert.are.equal(other, vim.api.nvim_get_current_tabpage())
    end)

    it("silently closes an open review without invoking its callback and restores diffopt", function()
        local dir = tmp_dir()
        local path = dir .. "/pi_parallel_diff_test_silent.txt"
        local prev = "internal,filler,closeoff"
        vim.go.diffopt = prev
        local tabs_before = #vim.api.nvim_list_tabpages()
        local called = 0

        local opened, handle = open_review(path, "new content\n", function()
            called = called + 1
        end)
        assert.is_true(opened)
        assert.is_truthy(handle)
        assert.is_true(Diff.is_open())
        assert.are.equal(tabs_before + 1, #vim.api.nvim_list_tabpages())

        handle.close()

        assert.are.equal(0, called)
        assert.is_false(Diff.is_open())
        assert.are.equal(prev, vim.go.diffopt)
        assert.are.equal(tabs_before, #vim.api.nvim_list_tabpages())
        -- Closing again is a harmless no-op.
        handle.close()
        assert.are.equal(0, called)
        assert.is_false(Diff.is_open())
        assert.are.equal(prev, vim.go.diffopt)
    end)

    it("silent close preserves an external diffopt change", function()
        local dir = tmp_dir()
        local path = dir .. "/pi_parallel_diff_test_silent_external.txt"
        vim.go.diffopt = "internal,filler,closeoff"
        local called = 0

        local opened, handle = open_review(path, "external content\n", function()
            called = called + 1
        end)
        assert.is_true(opened)
        assert.is_truthy(handle)
        local external = "internal,context:42"
        vim.go.diffopt = external

        handle.close()

        assert.are.equal(0, called)
        assert.is_false(Diff.is_open())
        assert.are.equal(external, vim.go.diffopt)
    end)

    it("resets the guard in _reset while still restoring diffopt on close", function()
        local dir = tmp_dir()
        local path = dir .. "/pi_parallel_diff_test_reset.txt"
        local prev = "internal,filler,closeoff"
        vim.go.diffopt = prev

        local result
        assert.is_true(open_review(path, "reset content\n", function(res)
            result = res
        end))
        assert.is_true(Diff.is_open())
        Diff._reset()
        assert.is_false(Diff.is_open())

        reject(path)
        assert.are.equal("Reject", result)
        assert.is_false(Diff.is_open())
        assert.are.equal(prev, vim.go.diffopt)
    end)
end)
