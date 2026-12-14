-- Fixture: a `scripts/e2e/*gui*.lua` driver is in scope too. The tree has none
-- today, so this is the only proof the glob is scanned at all (G25: a gate
-- nobody has seen fire is not a gate). Opens the chat, isolates nothing, never
-- cleans up. Expected: 2 findings (isolation, cleanup) from the e2e subject.
vim.cmd("PiToggleChat")
vim.cmd("startinsert")

local sock = vim.env.PI_GUI_SOCK
vim.fn.system({ "nvim", "--server", sock, "--remote-expr", "luaeval('1')" })
