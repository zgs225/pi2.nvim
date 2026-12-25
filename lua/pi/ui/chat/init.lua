--- Chat UI orchestration — layout, window management, and wiring.

---@class pi.ChatAgent
---@field send fun(msg: pi.RpcCommand, callback?: fun(res: pi.RpcEvent)): boolean?

---@class pi.Chat
---@field _tab pi.TabId
---@field _agent pi.ChatAgent
---@field _layout pi.ChatLayout
---@field _history pi.ChatHistory
---@field _prompt pi.ChatPrompt
---@field _keymaps_set boolean
---@field _streaming boolean
---@field _retrying boolean True while the core is in an auto-retry backoff (between agent_end and the retry's agent_start). The double-<Esc> abort gesture stays live here even though nothing is streaming.
---@field _abort_esc_at number? Timestamp (ms) of the first <Esc> in a double-<Esc> abort gesture (nil = not armed)
---@field _abort_esc_timer uv.uv_timer_t? Disarms the double-<Esc> gesture after `abort.timeout`
---@field _aborted_notice_timer uv.uv_timer_t? Clears the transient "Aborted" overlay notice
---@field _compacting boolean
---@field _assistant_block_open boolean
---@field _assistant_message_header_rendered boolean
---@field _assistant_tool_only_header_rendered boolean
---@field _assistant_message_timestamp number?
---@field _flushed_queue_entries pi.PendingQueueEntry[]
---@field _replay_flushed_queue_entries pi.PendingQueueEntry[]
---@field _compaction_queue pi.CompactionQueuedMessage[]
---@field _queue_sync_paused boolean
---@field _active_verb string?
---@field _done_verb string?
---@field _last_turn_stop_reason "aborted"|"error"|nil
---@field _attachments pi.ChatAttachments
---@field _zen pi.Zen
---@field _hidden_panels? pi.ChatUiPanels Panels open when :PiToggleChat last hid the whole UI
---@field _bash_running boolean
---@field _bash_req_id string?
---@field _bash_req_counter integer
---@field _worktree? pi.WorktreeInfo git worktree of the session cwd (nil: not a work tree)
---@field _worktree_same_cwd boolean session cwd equals Neovim's cwd
---@field _worktree_status? { dirty?: boolean, ahead?: integer } async `git status` summary for the badge
---@field _worktree_timer? uv.uv_timer_t debounced badge refresh (tool completion)
---@field _branch? pi.GitBranch git branch of the session checkout (nil: not a repository)
---@field _branch_key? string identity of the rendered branch chunk (skip no-op re-renders)
---@field _branch_watch? fun() unsubscribe for the `HEAD` watcher
---@field _branch_watch_cwd? string cwd the watcher was armed for
---@field _branch_watch_git_dir? string git dir the watcher was armed for (nil: not a repository)
local Chat = {}
Chat.__index = Chat

local Config = require("pi.config")
local Notify = require("pi.notify")
local CommandsCache = require("pi.cache.commands")
local Layout = require("pi.ui.chat.layout")
local Attention = require("pi.attention")
local History = require("pi.ui.chat.history")
local Render = require("pi.ui.render")
local Prompt = require("pi.ui.chat.prompt")
local Attachments = require("pi.ui.chat.attachments")
local Mentions = require("pi.ui.chat.mentions")
local Vision = require("pi.vision")
local Zen = require("pi.ui.chat.zen")
local PromptHistory = require("pi.prompt_history")

---@class pi.CompactionQueuedMessage
---@field text string
---@field expanded string
---@field mode "steer"|"follow_up"
---@field images? table[]
---@field image_count? integer

--- Snapshot of a submission being rewritten by the vision extension; used to
--- restore the prompt when the extension fast-fails.
---@class pi.VisionInflight
---@field queue_type "steer"|"follow_up"|nil
---@field text string raw prompt text (for prompt restore)
---@field expanded string mention-expanded text (matches the pending entry)
---@field attachments pi.Attachment[]?

---@param tab pi.TabId
---@param mode pi.LayoutMode
---@param agent pi.ChatAgent
---@return pi.Chat
function Chat.new(tab, mode, agent)
    local self = setmetatable({}, Chat)
    self._tab = tab
    self._agent = agent
    self._attachments = Attachments.new()
    self._prompt = Prompt.new(tab, self._attachments)
    self._history = History.new(tab)
    self._layout = Layout.new(mode, self._history, self._prompt, self._attachments)
    self._keymaps_set = false
    self._streaming = false
    self._retrying = false
    self._abort_esc_at = nil
    self._abort_esc_timer = nil
    self._aborted_notice_timer = nil
    self._compacting = false
    self._assistant_block_open = false
    self._assistant_message_header_rendered = false
    self._assistant_tool_only_header_rendered = false
    self._assistant_message_timestamp = nil
    self._flushed_queue_entries = {}
    self._replay_flushed_queue_entries = {}
    self._compaction_queue = {}
    self._queue_sync_paused = false
    self._active_verb = nil
    self._done_verb = nil
    self._last_turn_stop_reason = nil
    self._zen = Zen.new(self._prompt)
    self._prompt_history = nil
    self._prompt_nav = nil
    self._cwd = nil
    self._worktree = nil
    self._worktree_same_cwd = true
    self._worktree_status = nil
    self._worktree_timer = nil
    self._branch = nil
    self._branch_key = nil
    self._branch_watch = nil
    self._branch_watch_cwd = nil
    self._branch_watch_git_dir = nil
    self._last_applied_prompt = nil
    self._hidden_panels = nil
    self._bash_running = false
    self._bash_req_id = nil
    self._bash_req_counter = 0
    ---@type boolean? current main model vision capability (nil = unknown)
    self._model_supports_vision = nil
    ---@type pi.VisionInflight?
    self._vision_inflight = nil
    self._prompt:set_on_bash_mode_change(function(is_bash)
        self._layout:set_bash_mode(is_bash)
    end)
    -- The history owns the busy/queue state (it drives the shared spinner
    -- timer for tool headers); the prompt statusline renders it.
    local statusline = self._prompt:statusline()
    self._history:set_status_listener(function(model)
        statusline:set_busy(model)
    end)
    self._history:set_queue_listener(function(count)
        statusline:set_queue_count(count)
    end)
    return self
end

--- Rebind this chat UI to a different RPC agent (session process switch).
---@param agent pi.ChatAgent
function Chat:bind_agent(agent)
    self._agent = agent
end

--- Quiet period that coalesces badge refreshes triggered by tool completion:
--- a turn can finish many tools, and one `git status` per quiet period is
--- enough to keep the dirty/ahead marker current.
local WORKTREE_REFRESH_DEBOUNCE_MS = 300

--- Glyph for the git branch badge in the history title (` feat/x`), the sibling
--- of the worktree badge's `󰙅`.
local BRANCH_GLYPH = "󰘬"

--- The worktree module when available. `detect` is synchronous and
--- filesystem-only; dirty/ahead comes from an async `status` call, so nothing
--- on the render path ever runs git.
---@return table?
local function worktree_module()
    local ok, mod = pcall(require, "pi.worktree")
    if ok and type(mod) == "table" and type(mod.detect) == "function" then
        return mod
    end
    return nil
end

--- The git branch module when available. `read` is a cached detection plus one
--- `HEAD` file read — no subprocess — and `watch` observes that same file, so
--- the history title can show a checkout without ever shelling out to git.
---@return table?
local function branch_module()
    local ok, mod = pcall(require, "pi.git_branch")
    if ok and type(mod) == "table" and type(mod.read) == "function" and type(mod.label) == "function" then
        return mod
    end
    return nil
end

--- Last path component of `dir`, without trailing separators — the label the
--- badge uses for a directory that is not a work tree at all.
---@param dir string?
---@return string?
local function dir_basename(dir)
    if type(dir) ~= "string" then
        return nil
    end
    local trimmed = dir:gsub("[\\/]+$", "")
    if trimmed == "" then
        return nil
    end
    local base = vim.fn.fnamemodify(trimmed, ":t")
    if type(base) ~= "string" or base == "" or base == "." or base == ".." then
        return nil
    end
    return base
end

--- Title chunks for the worktree badge, so the display matrix is unit testable
--- without a repository:
---   linked worktree, any cwd                  → `󰙅 name`, `*` when dirty/ahead
---   main worktree, session cwd == Neovim cwd  → nil (the title stays `π`)
---   main worktree, cwd differs                → `⚠ repo` in the warning color
---   not a work tree, cwd differs              → `⚠ <dir>` in the warning color
---
--- `⚠` never prefixes a linked worktree's badge. The glyph already says the
--- agent edits another checkout, and starting a worktree session does not
--- `:cd` the editor, so that mismatch is the *normal* state — a warning that is
--- always on is not a warning, and it took the worktree color (and the dirty
--- `*`) with it. It stays for the two rows where the badge could not otherwise
--- show the divergence and the roots therefore silently differ for `gf`,
--- quickfix, `@` mentions, `:PiDiff` and prompt history.
---@param info pi.WorktreeInfo?
---@param same_cwd boolean
---@param status? { dirty?: boolean, ahead?: integer }
---@param cwd? string session cwd, the label for a non-worktree directory
---@return pi.ChatHistoryTitleChunk[]?
function Chat.worktree_badge(info, same_cwd, status, cwd)
    local kind = type(info) == "table" and info.kind or nil
    local name = type(info) == "table" and type(info.name) == "string" and info.name or ""
    if kind == "linked" and name ~= "" then
        local marked = status ~= nil and (status.dirty == true or (type(status.ahead) == "number" and status.ahead > 0))
        return { { "󰙅 " .. name .. (marked and "*" or ""), "PiChatHistoryWorktree" } }
    end
    if same_cwd then
        return nil
    end
    local label = dir_basename(cwd)
    if kind == "main" and name ~= "" then
        label = name
    end
    if not label then
        return nil
    end
    return { { "⚠ " .. label, "PiStatusLineWarning" } }
end

--- Title chunks for the git branch badge, so the display matrix is unit
--- testable without a repository:
---   on a branch         → ` feat/x`
---   detached `HEAD`     → ` 3db087b` (the sha is the whole story)
---   no repository       → nil, no placeholder
---
--- Nothing is rendered outside a checkout, matching every frontend the feature
--- was modelled on (pi TUI, Gemini CLI, Codex CLI, Crush): a directory that is
--- not a repository never advertises an empty branch.
---@param info pi.GitBranch?
---@return pi.ChatHistoryTitleChunk[]?
function Chat.branch_badge(info)
    local mod = branch_module()
    local label = mod and mod.label(info) or nil
    if type(label) ~= "string" or label == "" then
        return nil
    end
    return { { BRANCH_GLYPH .. " " .. label, "PiChatHistoryBranch" } }
end

--- Show a breadcrumb when viewing a sub-session (`◂ 父：…`).
---@param label string
---@param parent_id string
function Chat:set_subsession_breadcrumb(label, parent_id)
    self._subsession_parent_id = parent_id
    self._subsession_breadcrumb = "◂ 父：" .. label
    self:_update_history_title()
end

function Chat:clear_subsession_breadcrumb()
    self._subsession_parent_id = nil
    self._subsession_breadcrumb = nil
    self:_update_history_title()
end

--- Re-apply the history title: the sub-session breadcrumb when viewing a
--- child, otherwise the panel title plus the worktree badge.
function Chat:_update_history_title()
    local chunks
    if self._subsession_breadcrumb then
        -- A sub-session view names its parent instead of its worktree.
        chunks = { { self._subsession_breadcrumb, "PiSessionsListBusy" } }
    else
        chunks = { { Config.options.panels.history.title, "PiChatHistoryWinbar" } }
        local badge =
            Chat.worktree_badge(self._worktree, self._worktree_same_cwd, self._worktree_status, self:_session_cwd())
        if badge then
            for _, chunk in ipairs(badge) do
                chunks[#chunks + 1] = chunk
            end
        end
        local branch = Chat.branch_badge(self._branch)
        if branch then
            for _, chunk in ipairs(branch) do
                chunks[#chunks + 1] = chunk
            end
        end
    end
    self._layout:set_history_title(chunks)
end

--- Normalize a directory for cwd comparison: symlinks resolved, trailing
--- separators and `.`/`..` folded. The fallback keeps a deleted or not yet
--- existing path comparable instead of reporting a mismatch on every check.
---@param dir string?
---@return string?
local function normalize_cwd(dir)
    if type(dir) ~= "string" or vim.trim(dir) == "" then
        return nil
    end
    local real = vim.uv.fs_realpath(vim.trim(dir))
    if type(real) == "string" and real ~= "" then
        return real
    end
    local abs = vim.fn.simplify(vim.fn.fnamemodify(vim.trim(dir), ":p"))
    local stripped = abs:gsub("[\\/]+$", "")
    if stripped ~= "" and stripped:match("^%a:$") == nil then
        return stripped
    end
    return abs
end

--- Cancel a debounced badge refresh, if armed.
---@param timer uv.uv_timer_t?
local function cancel_timer(timer)
    if not timer then
        return
    end
    pcall(timer.stop, timer)
    if not timer:is_closing() then
        pcall(timer.close, timer)
    end
end

--- Recompute the worktree badge: synchronous filesystem-only detection, then
--- an async `git status` refresh for the `*` marker, re-rendering the title on
--- both steps. Nothing here blocks on git, so it is safe on the show path, in
--- completion/event handlers, and (in a later change) on a manager call after
--- a cwd switch.
--- The directory this chat runs in: the session cwd, or Neovim's own while the
--- session has none yet (the constructor's state before `set_cwd`).
---@return string
function Chat:_session_cwd()
    local cwd = self._cwd
    if type(cwd) ~= "string" or cwd == "" then
        return vim.fn.getcwd()
    end
    return cwd
end

function Chat:refresh_worktree()
    local cwd = self:_session_cwd()
    local session_dir = normalize_cwd(cwd)
    self._worktree_same_cwd = session_dir ~= nil and session_dir == normalize_cwd(vim.fn.getcwd())
    local mod = worktree_module()
    self._worktree = mod and mod.detect(cwd) or nil
    self._worktree_status = nil
    self:_update_history_title()
    local info = self._worktree
    if not info or not mod or type(mod.status) ~= "function" then
        return
    end
    -- Only a linked worktree's badge carries the `*` marker, so a main
    -- checkout's status can never change the title: don't spend a `git
    -- status` on it.
    if info.kind == "main" then
        return
    end
    -- A failed spawn must only cost the `*` marker, never the title.
    pcall(mod.status, info, function(status)
        vim.schedule(function()
            if self._worktree ~= info then
                return -- cwd switched while the status call was in flight
            end
            self._worktree_status = status
            self:_update_history_title()
        end)
    end)
end

--- Resolve the session checkout's branch and arm its `HEAD` watcher.
---
--- One cached `pi.worktree.detect` (marker-stamped, no subprocess) plus one small
--- file read, so this is cheap enough for the show path and for a per-turn
--- fallback. The watcher is re-armed only when the cwd or the git dir changed;
--- it is what makes a `git checkout` run by the agent — or in a terminal next to
--- the editor — visible without waiting for the turn to end.
function Chat:refresh_branch()
    local mod = branch_module()
    if not mod then
        return
    end
    local cwd = self:_session_cwd()
    local ok, info = pcall(mod.read, cwd)
    if not ok then
        info = nil
    end
    self:_apply_branch(info)
    local git_dir = type(info) == "table" and info.git_dir or nil
    if self._branch_watch_cwd ~= cwd or self._branch_watch_git_dir ~= git_dir then
        self:_rearm_branch_watch(cwd, git_dir)
    end
end

--- Drop the current watcher and arm one for the checkout the session now runs
--- in (none for a directory that is not a repository).
---@param cwd string
---@param git_dir string?
function Chat:_rearm_branch_watch(cwd, git_dir)
    if self._branch_watch then
        pcall(self._branch_watch)
        self._branch_watch = nil
    end
    self._branch_watch_cwd = cwd
    self._branch_watch_git_dir = git_dir
    local mod = branch_module()
    if not mod or type(git_dir) ~= "string" or git_dir == "" then
        return
    end
    local ok, unsubscribe = pcall(mod.watch, cwd, function(info)
        self:_apply_branch(info)
    end)
    if ok and type(unsubscribe) == "function" then
        self._branch_watch = unsubscribe
    end
end

--- Store a branch record, re-rendering the title only when the rendered label
--- (or the checkout it came from) actually changed.
---@param info pi.GitBranch?
function Chat:_apply_branch(info)
    local mod = branch_module()
    local label = mod and mod.label(info) or nil
    local git_dir = type(info) == "table" and info.git_dir or nil
    local key = (git_dir or "") .. "\0" .. (label or "")
    if key == self._branch_key then
        return
    end
    self._branch_key = key
    self._branch = info
    self:_update_history_title()
end

--- Release the checkout watcher. The uv handle keeps its callback (and this
--- chat) alive, so a detached tab that skipped this would leave one watcher
--- behind per tab it ever showed.
function Chat:dispose()
    if self._branch_watch then
        pcall(self._branch_watch)
        self._branch_watch = nil
    end
    self._branch_watch_cwd = nil
    self._branch_watch_git_dir = nil
    cancel_timer(self._worktree_timer)
    self._worktree_timer = nil
end

--- Coalesce an event-driven badge refresh: one finished turn can contain many
--- tools, and each may have touched files, so re-check once per quiet period
--- instead of once per tool.
---@param delay? integer milliseconds (default: the tool-completion debounce)
function Chat:_schedule_worktree_refresh(delay)
    if self._worktree_timer then
        return
    end
    self._worktree_timer = vim.defer_fn(function()
        self._worktree_timer = nil
        self:refresh_worktree()
    end, delay or WORKTREE_REFRESH_DEBOUNCE_MS)
end

function Chat:_set_keymaps()
    if self._keymaps_set then
        return
    end
    self._keymaps_set = true

    local hbuf = self._history:buf()
    local pbuf = self._prompt:buf()

    -- Prompt-local Tab to cycle the model's thinking level. It is installed in
    -- show() before Prompt:focus() / InsertEnter so blink.cmp wraps this
    -- pre-existing insert mapping and falls back to it when the completion menu
    -- is closed, while selecting items when the menu is open. Keep it a plain
    -- non-expr callback; do not move it after focus.
    local prompt_keys = Config.options.prompt and Config.options.prompt.keys
    local cycle_thinking = prompt_keys and prompt_keys.cycle_thinking
    if cycle_thinking == nil then
        cycle_thinking = "<Tab>"
    end
    if cycle_thinking ~= false then
        local Keys = require("pi.keys")
        for _, key in ipairs(Keys.resolve(cycle_thinking)) do
            Keys.bind(pbuf, key, function()
                require("pi").cycle_thinking_level()
            end, { modes = { "n", "i" }, desc = "π: cycle thinking level" })
        end
    end

    -- Redirect insert-mode keys from history -> prompt
    for _, key in ipairs({ "i", "I", "a", "A", "o", "O", "c", "C" }) do
        vim.keymap.set("n", key, function()
            self:ensure_shown_and_focus_prompt()
        end, { buffer = hbuf, desc = "Redirect to π prompt" })
    end

    -- Auto-redirect when entering history from outside in side layout only.
    vim.api.nvim_create_autocmd("WinEnter", {
        buffer = hbuf,
        callback = function()
            if self._layout:mode() == "float" then
                return
            end

            local pwin = self._layout:prompt_win()
            local prev = vim.fn.win_getid(vim.fn.winnr("#"))
            if prev == pwin then
                return
            end

            local entered_win = vim.api.nvim_get_current_win()
            vim.schedule(function()
                if self._layout:mode() == "float" then
                    return
                end
                if vim.api.nvim_get_current_win() ~= entered_win then
                    return
                end
                if pwin and vim.api.nvim_win_is_valid(pwin) then
                    vim.api.nvim_set_current_win(pwin)
                    vim.cmd("startinsert")
                end
            end)
        end,
    })

    -- Auto-enter insert mode when focusing the prompt from outside
    vim.api.nvim_create_autocmd("WinEnter", {
        buffer = pbuf,
        callback = function()
            vim.schedule(function()
                -- Guard: by the time this runs, focus may have moved elsewhere
                local buf = vim.api.nvim_get_current_buf()
                if buf ~= pbuf then
                    return
                end
                Attention.dismiss_notification(self._tab)
                self:_auto_dispatch_attention_on_prompt_focus()
                if vim.api.nvim_get_current_buf() ~= pbuf then
                    return
                end
                if vim.api.nvim_get_mode().mode ~= "i" then
                    local resume = self._prompt._resume_insert
                    if resume then
                        self._prompt._resume_insert = nil
                        if resume == "eol" then
                            vim.cmd("startinsert!")
                        elseif resume == "mid" then
                            -- Mid-line: move cursor right to undo the
                            -- InsertLeave left-shift, then enter insert.
                            vim.cmd("normal! l")
                            vim.cmd("startinsert")
                        else
                            -- bol: InsertLeave doesn't shift at col 0.
                            vim.cmd("startinsert")
                        end
                    else
                        vim.cmd("startinsert")
                    end
                end
            end)
        end,
    })

    -- Submit keymaps on prompt
    vim.keymap.set("n", "<CR>", function()
        self:submit()
    end, { buffer = pbuf, desc = "Submit π prompt" })

    vim.keymap.set("i", "<CR>", function()
        self:submit()
    end, { buffer = pbuf, desc = "Submit π prompt" })

    -- Follow-up: queued until agent finishes
    vim.keymap.set("n", "<A-CR>", function()
        self:submit_follow_up()
    end, { buffer = pbuf, desc = "Submit π follow-up" })

    vim.keymap.set("i", "<A-CR>", function()
        self:submit_follow_up()
    end, { buffer = pbuf, desc = "Submit π follow-up" })

    -- New line
    -- TODO?: Should be configurable?
    vim.keymap.set("i", "<S-CR>", function()
        vim.api.nvim_put({ "", "" }, "c", false, true)
    end, { buffer = pbuf, desc = "New line" })

    -- Double-<Esc> abort: while streaming, the first <Esc> shows a gentle hint
    -- and arms the gesture; a second <Esc> within the configured window aborts
    -- the agent (same as :PiAbort). Insert mode always leaves insert (returns
    -- the literal "<Esc>", see gotcha G2); normal mode only arms/aborts.
    vim.keymap.set("i", "<Esc>", function()
        self:_handle_abort_esc()
        return "<Esc>"
    end, { buffer = pbuf, expr = true, desc = "Leave insert (double-<Esc> aborts π)" })

    vim.keymap.set("n", "<Esc>", function()
        self:_handle_abort_esc()
    end, { buffer = pbuf, desc = "Double-<Esc> aborts π" })

    vim.keymap.set("n", "<Esc>", function()
        self:_handle_abort_esc()
    end, { buffer = hbuf, desc = "Double-<Esc> aborts π" })

    -- Prompt history recall (readline-style). <C-p>/<C-n> are the canonical
    -- readline keys and never conflict with multi-line cursor movement.
    -- <Up>/<Down> also recall, but only when they wouldn't otherwise move the
    -- cursor (top/bottom line) and the completion menu is closed.
    vim.keymap.set({ "i", "n" }, "<C-p>", function()
        if vim.fn.pumvisible() == 0 then
            self:history_prev()
        end
    end, { buffer = pbuf, desc = "π history: previous" })

    vim.keymap.set({ "i", "n" }, "<C-n>", function()
        if vim.fn.pumvisible() == 0 then
            self:history_next()
        end
    end, { buffer = pbuf, desc = "π history: next" })

    vim.keymap.set("i", "<Up>", function()
        if vim.fn.pumvisible() == 1 or vim.api.nvim_win_get_cursor(0)[1] > 1 then
            return "<Up>"
        end
        return self:history_prev() and "" or "<Up>"
    end, { buffer = pbuf, expr = true, desc = "π history: previous (top line)" })

    vim.keymap.set("i", "<Down>", function()
        if vim.fn.pumvisible() == 1 then
            return "<Down>"
        end
        local nav = self:_history_nav()
        local navigating = nav and nav:navigating() or false
        local last_line = vim.api.nvim_buf_line_count(pbuf)
        if navigating or vim.api.nvim_win_get_cursor(0)[1] >= last_line then
            if self:history_next() then
                return ""
            end
        end
        return "<Down>"
    end, { buffer = pbuf, expr = true, desc = "π history: next (bottom line)" })

    -- Leave history-navigation mode when the user edits the prompt by hand, so
    -- a later <Down> doesn't clobber their typing with a stale entry.
    --
    -- We can't use a boolean "applying" flag here: TextChangedI is a *deferred*
    -- event, so it fires after the schedule that would clear such a flag, and
    -- the flag would already be false by the time this runs. Instead, compare
    -- the buffer text against what we last wrote programmatically — equal means
    -- a recall edit (keep navigation), different means a manual edit (reset).
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
        buffer = pbuf,
        callback = function()
            local buf = self._prompt:buf()
            if not vim.api.nvim_buf_is_valid(buf) then
                return
            end
            local cur = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
            if cur == self._last_applied_prompt then
                return
            end
            local nav = self:_history_nav()
            if nav and nav:navigating() then
                nav:reset()
            end
        end,
    })

    -- Toggle collapsible blocks (runs, system preamble, compaction summaries, tool blocks, thinking blocks)
    vim.keymap.set("n", "<Tab>", function()
        if self._history:toggle_startup_block() then
            return
        elseif self._history:toggle_compaction_block() then
            return
        elseif self._history:toggle_run_block() then
            return
        elseif self._history:toggle_thinking_block() then
            return
        elseif self._history:toggle_tool_block() then
            return
        end
    end, { buffer = hbuf, desc = "Toggle block under cursor" })

    -- Open the file referenced under the cursor (tool path lines, @mentions,
    -- path:line) in an editor window. gf has no default use on a nofile chat
    -- buffer, so it's a natural fit.
    vim.keymap.set("n", "gf", function()
        self:goto_path_at_cursor()
    end, { buffer = hbuf, desc = "π: open file under cursor" })

    vim.keymap.set("n", "gp", function()
        require("pi.subsessions").switch_to_parent(function() end)
    end, { buffer = hbuf, desc = "π: return to parent session" })

    vim.keymap.set("n", "gL", function()
        self:open_loop_console_at_cursor()
    end, { buffer = hbuf, desc = "Open Loop Console" })

    -- <CR> is free in the read-only history buffer: toggle the loop task card
    -- under the cursor (expand lists every round). Off a card it is a no-op.
    vim.keymap.set("n", "<CR>", function()
        self:toggle_loop_card_at_cursor()
    end, { buffer = hbuf, desc = "π: toggle loop card under cursor" })

    vim.keymap.set("n", "dd", function()
        self:delete_pending_at_cursor()
    end, { buffer = hbuf, desc = "π: delete queued message under cursor" })

    -- The copy key (`copy.key`, default `gy`) copies the message or block
    -- under the cursor as SOURCE text (raw markdown, not the rendered rows),
    -- and in visual mode the selected line range (`:PiCopy` semantics).
    --
    -- It is deliberately not `yy`: `yy` is the most reflexive motion in the
    -- editor and must keep yanking the line that is on screen, otherwise the
    -- key silently stops agreeing with the buffer (a whole message's markdown
    -- instead of the visible row, `[count]yy` messages instead of lines). The
    -- `y` operator is untouched as well, so `y{motion}`, `V`+`y` and `"ay` keep
    -- their vim meaning. `[count]{key}` copies that many consecutive messages.
    local copy_key = Config.options.copy and Config.options.copy.key
    if copy_key ~= false then
        local Keys = require("pi.keys")
        for _, key in ipairs(Keys.resolve(copy_key)) do
            Keys.bind(hbuf, key, function()
                self:copy_under_cursor(vim.v.count1)
            end, { modes = { "n", "x" }, desc = "π: copy message as source text" })
        end
    end

    -- Turn navigation, vim's section-motion pair: `]]` next turn (user
    -- message), `[[` previous one, counts included (`3]]`). Bound on the prompt
    -- too (normal mode only — `[[` in insert mode is a literal bracket), and the
    -- jump moves the *history* window without stealing focus, so it works while
    -- typing. Past the last turn `]]` lands at the bottom and re-attaches the
    -- stream.
    vim.keymap.set("n", "]]", function()
        self:goto_turn("next", vim.v.count1)
    end, { buffer = hbuf, desc = "π: next turn" })

    vim.keymap.set("n", "[[", function()
        self:goto_turn("prev", vim.v.count1)
    end, { buffer = hbuf, desc = "π: previous turn" })

    vim.keymap.set("n", "]]", function()
        self:goto_turn("next", vim.v.count1)
    end, { buffer = pbuf, desc = "π: next turn" })

    vim.keymap.set("n", "[[", function()
        self:goto_turn("prev", vim.v.count1)
    end, { buffer = pbuf, desc = "π: previous turn" })

    -- Zen toggle key — permanent on the prompt buffer.
    -- Enters zen when inactive, exits when active.
    local zen_cfg = Config.options.zen
    local zen_keys = zen_cfg and zen_cfg.keys or nil
    if zen_keys and zen_keys.toggle then
        local Keys = require("pi.keys")
        for _, key in ipairs(Keys.resolve(zen_keys.toggle)) do
            Keys.bind(pbuf, key, function()
                self:zen_toggle()
            end, { modes = { "n", "i" }, nowait = true, desc = "Toggle π zen mode" })
        end
    end
end

---@class pi.ChatShowOpts
---@field loading? boolean Show "Loading session…" placeholder
---@field focus? boolean Focus the prompt after showing (default true). Set false to restore a
---   background tab's view without stealing focus.

---@param opts? pi.ChatShowOpts
function Chat:show(opts)
    local focus = not (opts and opts.focus == false)
    -- A background tab must not have its chat created inside the current tab:
    -- Layout:show() opens windows in whatever tab is current. Skip it when the
    -- chat is hidden and belongs to another tab; only refresh chrome.
    if
        opts
        and opts.focus == false
        and self._tab
        and self._tab ~= vim.api.nvim_get_current_tabpage()
        and not self:is_visible()
    then
        self:refresh_prompt_attention()
        return
    end
    if not self._layout:show() then
        -- already shown
        self:refresh_prompt_attention()
        return
    end
    self:_set_keymaps()
    -- Window creation resets the winbar / float title: re-apply it and re-read
    -- the worktree state (files may have changed while the chat was hidden),
    -- rather than replaying a cached badge.
    self:refresh_worktree()
    self:refresh_branch()
    if opts and opts.loading then
        self:show_loading()
    else
        -- Render the welcome header with loading hint until startup data arrives.
        self._history:show_loading_startup()
    end
    self:refresh_prompt_attention()
    if focus then
        self._prompt:focus()
    end
end

--- Show a loading placeholder on the empty history buffer.
function Chat:show_loading()
    local icon = " " .. Config.options.labels.agent_response .. " "
    self._history:show_loading_placeholder({
        {
            { icon, "PiAgentResponseLabel" },
            { "  Loading session…", "PiWelcomeHint" },
        },
    })
end

function Chat:hide()
    if self._zen:is_active() then
        self._zen:exit()
    end
    self._layout:hide()
end

--- Handle editor resize. Re-evaluates layout config and updates geometry.
function Chat:on_resize()
    self._layout:on_resize()
    self:refresh_prompt_attention()
end

---@param cb? fun()
function Chat:toggle_layout(cb)
    self._prompt._resume_insert = nil
    self._layout:toggle()
    self:_update_history_title()
    self:refresh_prompt_attention()

    -- Determine how to re-enter insert mode based on the normal-mode
    -- cursor position after the switch.  InsertLeave shifts the cursor
    -- left by 1 (except at col 0), so we compensate:
    --   eol (on or past last char) → startinsert!  (A)
    --   bol (col 0)                → startinsert   (no shift happened)
    --   mid                        → normal! l + startinsert
    local pwin = self._layout:prompt_win()
    if pwin then
        local cur = vim.api.nvim_win_get_cursor(pwin)
        local line = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(pwin), cur[1] - 1, cur[1], false)[1] or ""
        local last_col = math.max(0, #line - 1)
        if cur[2] >= last_col then
            self._prompt._resume_insert = "eol"
        elseif cur[2] == 0 then
            self._prompt._resume_insert = "bol"
        else
            self._prompt._resume_insert = "mid"
        end
    end

    self:focus_prompt(cb)
end

---@param mode pi.LayoutMode
function Chat:set_layout(mode)
    self._layout:set_mode(mode)
    self:_update_history_title()
    self:refresh_prompt_attention()
end

---@return pi.LayoutMode
function Chat:layout()
    return self._layout:mode()
end

---@return boolean
function Chat:is_visible()
    return self._layout:is_visible()
end

---@return integer
function Chat:prompt_buf()
    return self._prompt:buf()
end

---@return integer?
function Chat:prompt_win()
    return self._layout:prompt_win()
end

---@return "history"|"prompt"|"attachments"|nil
function Chat:focus_kind()
    local current_tab = vim.api.nvim_get_current_tabpage()
    local current_win = vim.api.nvim_get_current_win()
    if self._tab and self._tab ~= current_tab then
        return nil
    end

    local history_win = self._layout:history_win()
    if history_win and history_win == current_win then
        return "history"
    end

    local prompt_win = self._layout:prompt_win()
    if prompt_win and prompt_win == current_win then
        return "prompt"
    end

    local attachments_win = self._layout:attachments_win()
    if attachments_win and attachments_win == current_win then
        return "attachments"
    end

    return nil
end

---@return boolean
function Chat:has_focus()
    return self:focus_kind() ~= nil
end

---@return boolean
function Chat:has_prompt_focus()
    return self:focus_kind() == "prompt"
end

---@return boolean
function Chat:has_draft()
    return self._prompt:text() ~= "" or self._attachments:count() > 0
end

---@return boolean opened
function Chat:_auto_dispatch_attention_on_prompt_focus()
    local attention_config = Config.options.attention
    if not attention_config or not attention_config.auto_open_on_prompt_focus then
        return false
    end
    if not self:has_prompt_focus() or self:has_draft() then
        return false
    end
    return require("pi.attention").open_next_for_tab(self._tab)
end

---@param cb? fun()
function Chat:focus_prompt(cb)
    vim.schedule(function()
        self._prompt:focus(cb)
    end)
end

---@param opts? pi.ChatShowOpts
function Chat:ensure_shown_and_focus_prompt(opts)
    self:show(opts)
    if not opts or opts.focus ~= false then
        vim.schedule(function()
            self._prompt:focus()
        end)
    end
end

--- Like ensure_shown_and_focus_prompt(), but enters Insert mode with the
--- cursor appended past the very end of the draft (multi-line included).
---@param opts? pi.ChatShowOpts
function Chat:ensure_shown_and_focus_prompt_at_end(opts)
    self:show(opts)
    if not opts or opts.focus ~= false then
        vim.schedule(function()
            self._prompt:focus_end()
        end)
    end
end

function Chat:focus_history()
    local hwin = self._layout:history_win()
    if hwin then
        vim.api.nvim_set_current_win(hwin)
    end
end

function Chat:focus_attachments()
    local awin = self._layout:attachments_win()
    if awin then
        vim.api.nvim_set_current_win(awin)
    end
end

---@class pi.ChatUiPanels
---@field sessions boolean
---@field tasks boolean
---@field todo boolean
---@field compactions boolean
---@field loops boolean

--- Which tab-level panels are open for this chat's tab.
---@return pi.ChatUiPanels
function Chat:ui_snapshot()
    local tab = self._tab or vim.api.nvim_get_current_tabpage()
    local Loops = package.loaded["pi.ui.loops"]
    local loops_open = type(Loops) == "table" and type(Loops.win) == "function" and Loops.win(tab) ~= nil
    return {
        sessions = require("pi.ui.sessions").win(tab) ~= nil,
        tasks = require("pi.ui.tasks").win(tab) ~= nil,
        todo = require("pi.todo").win(tab) ~= nil,
        compactions = require("pi.ui.compactions").win(tab) ~= nil,
        loops = loops_open == true,
    }
end

---@param snap pi.ChatUiPanels
---@return boolean
local function any_panel(snap)
    return snap.sessions or snap.tasks or snap.todo or snap.compactions or snap.loops
end

--- Whether any part of this tab's π UI is on screen: the chat windows or one
--- of the side panels.
---@return boolean
function Chat:ui_visible()
    if self:is_visible() then
        return true
    end
    return any_panel(self:ui_snapshot())
end

--- Reopen the panels recorded by the last hide_ui (if any). Cleared once
--- restored, so a later show of the chat alone does not resurrect them.
function Chat:_restore_ui_panels()
    local snap = self._hidden_panels
    self._hidden_panels = nil
    if not snap or not any_panel(snap) then
        return
    end
    -- Panel open() functions focus their window; the caller focuses the prompt
    -- afterwards, so the remembered layout is restored without stealing the
    -- cursor from the chat.
    if snap.sessions then
        require("pi.ui.sessions").open()
    end
    if snap.tasks then
        require("pi.ui.tasks").open()
    end
    if snap.todo then
        require("pi.todo").open()
    end
    if snap.compactions then
        require("pi.ui.compactions").open()
    end
    if snap.loops then
        require("pi.ui.loops").open()
    end
end

--- Show the whole π UI for this chat: the chat windows plus the panels that
--- were open when the UI was last toggled off.
function Chat:show_ui()
    self:show()
    self:_restore_ui_panels()
    self:focus_prompt()
end

--- Hide the whole π UI: remember which side panels are open, close them, then
--- hide the chat (the workspace hands the tab's own window back in full-tab
--- mode). `pi.toggle` / `:Pi` and `pi.toggle_chat` / `:PiToggleChat` both route
--- here; `Chat:hide()` stays the narrow "close my windows" path used by
--- layout switches and teardown.
function Chat:hide_ui()
    local snap = self:ui_snapshot()
    if any_panel(snap) then
        self._hidden_panels = snap
    end
    local tab = self._tab or vim.api.nvim_get_current_tabpage()
    require("pi.ui.sessions").close_tab(tab)
    -- The task-output splits belong to the panel (`o` / `a`), so they go with
    -- it; the panel's preview floats close through their own WinClosed watch.
    require("pi.ui.tasks").close_outputs(tab)
    require("pi.ui.tasks").close_tab(tab)
    require("pi.todo").close_tab(tab)
    require("pi.ui.compactions").close_tab(tab)
    local Loops = package.loaded["pi.ui.loops"]
    if type(Loops) == "table" and type(Loops.close_tab) == "function" then
        Loops.close_tab(tab)
    end
    self:hide()
end

function Chat:toggle()
    if self:ui_visible() then
        self:hide_ui()
    else
        self:show_ui()
    end
end

--- Toggle zen mode (full-screen prompt float).
function Chat:zen_toggle()
    if not self._layout:is_visible() then
        self:ensure_shown_and_focus_prompt()
    end
    self._zen:toggle()
end

---@return boolean
function Chat:zen_active()
    return self._zen:is_active()
end

--- Submit the prompt. When streaming, sends as a steer (interrupt); otherwise regular prompt.
function Chat:submit()
    if self._compacting then
        self:_queue_compaction_message("steer")
        return
    end
    self:_send_message(self._streaming and "steer" or nil)
end

--- Submit the prompt as a follow-up. When streaming, queued until agent finishes;
--- otherwise sends as a regular prompt.
function Chat:submit_follow_up()
    if self._compacting then
        self:_queue_compaction_message("follow_up")
        return
    end
    self:_send_message(self._streaming and "follow_up" or nil)
end

---@param target pi.CopyTarget
---@return string
local function copy_label(target)
    if target.kind == "messages" then
        return ("%d messages"):format(target.count or 1)
    elseif target.kind == "tool" then
        return "Tool output"
    elseif target.kind == "bash" then
        return "Bash output"
    elseif target.kind == "thinking" then
        return "Thinking"
    elseif target.kind == "compaction" then
        return "Compaction summary"
    elseif target.kind == "user" then
        return "User message"
    end
    return "Assistant message"
end

--- Copy what the cursor is on as source text (`copy.key`, default `gy`).
---
--- Normal mode copies one message/block (`[count]` consecutive messages). In
--- visual mode the selected range is copied instead — source text when the
--- range lines up with message boundaries, the rendered lines otherwise, the
--- same contract as `:PiCopy` — and the selection ends like a real yank so a
--- following `p` cannot paste over it.
---@param count? integer consecutive messages to copy in normal mode (default 1)
---@return boolean copied
function Chat:copy_under_cursor(count)
    local mode = vim.fn.mode()
    if mode == "v" or mode == "V" or mode == "\22" then
        local anchor = vim.fn.line("v")
        local cursor = vim.fn.line(".")
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
        return self:copy_range(math.min(anchor, cursor), math.max(anchor, cursor))
    end
    return self:copy_entry(count)
end

--- Copy the message or block under the cursor as source text.
---
--- The normal-mode half of `Chat:copy_under_cursor` (the bound key is
--- `copy.key`, default `gy`). "Source" matters: the history buffer shows markdown tables as box art, the
--- user body indented and a collapsed tool block as its tail, so re-reading the
--- buffer would not reproduce what was written. The history keeps the original
--- strings for exactly this call.
---@param count? integer consecutive messages to copy (default 1)
---@return boolean copied
function Chat:copy_entry(count)
    local target = self._history:copy_target_under_cursor(count)
    if not target then
        Notify.warn("Nothing to copy here")
        return false
    end
    if target.text == "" then
        Notify.warn("Nothing to copy: this message has no text yet")
        return false
    end
    local Copy = require("pi.copy")
    local register = Copy.write(target.text)
    Notify.info(("%s copied to %s"):format(copy_label(target), Copy.describe(register)))
    return true
end

--- Copy a 1-indexed line range of the history buffer (`:PiCopy`, normally
--- `:'<,'>PiCopy` from a visual selection). A range that covers whole messages
--- yields their source text; a partial selection yields the rendered lines.
---@param line1 integer
---@param line2 integer
---@param opts? { clipboard?: boolean } `:PiCopy!` writes `+` as well
---@return boolean copied
function Chat:copy_range(line1, line2, opts)
    local hbuf = self._history:buf()
    if not hbuf or vim.api.nvim_get_current_buf() ~= hbuf then
        Notify.warn(":PiCopy works in the π chat history buffer")
        return false
    end
    local result = self._history:copy_range_text(line1, line2)
    if result.text == "" then
        Notify.warn("Nothing to copy in this range")
        return false
    end
    local Copy = require("pi.copy")
    local register = Copy.write(result.text, { clipboard = opts and opts.clipboard })
    if result.whole then
        local what = result.messages > 0 and ("%d message(s)"):format(result.messages)
            or ("%d line(s)"):format(result.lines)
        Notify.info(("%s copied to %s"):format(what, Copy.describe(register)))
    else
        Notify.info(
            ("%d rendered line(s) copied to %s — select whole messages for the source text"):format(
                result.lines,
                Copy.describe(register)
            )
        )
    end
    return true
end

--- Delete the pending queued message under the cursor in the history buffer.
--- Copies the raw text into the unnamed register (vim `dd` semantics).
function Chat:delete_pending_at_cursor()
    local row = vim.api.nvim_win_get_cursor(0)[1] - 1
    local index = self._history:pending_index_at(row)
    if not index then
        return
    end
    local queue = self._history:get_pending_queue()
    local entry = queue[index]
    if not entry then
        return
    end

    vim.fn.setreg('"', entry.text)

    for i, comp_entry in ipairs(self._compaction_queue or {}) do
        if comp_entry.expanded == entry.expanded_text then
            table.remove(self._compaction_queue, i)
            local removed = self._history.remove_pending_queue_entry_at
                    and self._history:remove_pending_queue_entry_at(index)
                or nil
            if not removed and entry.expanded_text then
                self._history:remove_pending_queue_entry(entry.expanded_text)
            end
            return
        end
    end

    self:_delete_pi_queued_entry(index, entry)
end

---@param index integer
---@param entry pi.PendingQueueEntry
function Chat:_delete_pi_queued_entry(index, entry)
    self._queue_sync_paused = true
    local sent = self._agent.send({ type = "clear_queue" }, function(res)
        vim.schedule(function()
            if res and res.success == false then
                self._queue_sync_paused = false
                Notify.error("Failed to delete queued message" .. (res.error and (": " .. res.error) or ""))
                return
            end
            local data = res and res.data
            if type(data) ~= "table" then
                self._queue_sync_paused = false
                Notify.warn("Deleting queued messages requires pi 1.1.0 or newer")
                return
            end

            local removed = self._history.remove_pending_queue_entry_at
                    and self._history:remove_pending_queue_entry_at(index)
                or nil
            if not removed and entry and entry.expanded_text then
                self._history:remove_pending_queue_entry(entry.expanded_text)
            end

            local held = {}
            for _, comp_entry in ipairs(self._compaction_queue or {}) do
                held[comp_entry.expanded] = true
            end
            ---@type pi.PendingQueueEntry[]
            local survivors = {}
            for _, pending_entry in ipairs(self._history:get_pending_queue()) do
                if not held[pending_entry.expanded_text] then
                    survivors[#survivors + 1] = pending_entry
                end
            end

            local idle = self._streaming == false
            for i, survivor in ipairs(survivors) do
                local cmd_type = (idle and i == 1) and "prompt" or survivor.queue_type
                ---@type pi.RpcCommand
                local cmd = { type = cmd_type, message = survivor.expanded_text }
                if survivor.images and #survivor.images > 0 then
                    cmd.images = vim.tbl_map(function(img)
                        if img.type == "image" or img.mimeType then
                            return img
                        end
                        return { type = "image", data = img.data, mimeType = img.mime }
                    end, survivor.images)
                end
                local on_response = nil
                if cmd_type ~= "prompt" then
                    local expanded = survivor.expanded_text
                    on_response = function(r)
                        vim.schedule(function()
                            self:_reconcile_queue_disposition(expanded, r)
                        end)
                    end
                end
                self._agent.send(cmd, on_response)
            end

            self._queue_sync_paused = false
        end)
    end)
    if sent == false then
        self._queue_sync_paused = false
        Notify.error("Failed to delete queued message (is the pi process running?)")
    end
end

---@return boolean
function Chat:is_streaming()
    return self._streaming
end

---@return boolean
function Chat:is_retrying()
    return self._retrying == true
end

--- Track the core's auto-retry backoff state. While retrying, the double-<Esc>
--- abort gesture stays live (arming on the first press) even though nothing is
--- streaming; the second press then sends abort_retry instead of abort.
---@param retrying boolean
function Chat:set_retrying(retrying)
    if self._retrying == retrying then
        return
    end
    self._retrying = retrying
    if not retrying then
        -- Don't let a gesture armed during the backoff bleed into the next
        -- streaming phase: the user must re-arm while streaming.
        self:_disarm_abort_esc()
    end
end

--- Render or clear the abort hint in the statusline center to match the
--- current armed state. Deferred with vim.schedule because the caller may run inside
--- the insert-mode <expr> mapping, where buffer/window mutations are dropped
--- (gotcha G1). State-driven (the last scheduled sync wins), so rapid
--- arm/disarm sequences never leave a stale hint behind.
function Chat:_sync_abort_hint()
    vim.schedule(function()
        if self._abort_esc_at and (self._streaming or self._retrying or self._compacting) then
            local cfg = Config.options.abort or {}
            if cfg.enabled ~= false then
                self._prompt:statusline():set_abort_hint(cfg.message or "Press <Esc> again to abort")
                return
            end
        end
        self._prompt:statusline():clear_abort_hint()
    end)
end

--- Disarm the double-<Esc> gesture: forget the armed state, stop the disarm
--- timer, and clear the overlay hint. Safe to call from an <expr> mapping (no
--- synchronous buffer/window mutations).
function Chat:_disarm_abort_esc()
    self._abort_esc_at = nil
    if self._abort_esc_timer then
        self._abort_esc_timer:stop()
        self._abort_esc_timer:close()
        self._abort_esc_timer = nil
    end
    self:_sync_abort_hint()
end

--- Handle one <Esc> press of the double-<Esc> abort gesture.
---
--- While the agent is streaming, **auto-retrying** (statusline shows
--- "Retrying…"), **or compacting**, the first press arms the gesture and shows
--- a hint row in the bottom status overlay; a second press within
--- `abort.timeout` ms aborts (same as :PiAbort / pi.abort() — a running
--- compaction is cancelled instead, same as :PiCompactAbort). A timer disarms
--- automatically once the window elapses. Outside of those states, or when the
--- feature is disabled, this is a no-op so <Esc> keeps its normal behavior.
---
--- A compaction needs the second press like every other abortable operation:
--- it is a paid summarisation call, and a stray <Esc> in normal mode used to
--- throw it away (`abort` is a single key, so this is the gesture that gets
--- fat-fingered).
function Chat:_handle_abort_esc()
    if not (self._streaming or self._retrying or self._compacting) then
        -- A single <Esc> cancels a running direct bash command (TUI behavior).
        if self._bash_running then
            require("pi").abort_bash()
            return
        end
        self:_disarm_abort_esc()
        return
    end
    local cfg = Config.options.abort or {}
    if cfg.enabled == false then
        return
    end
    -- Second press while armed -> abort. During the retry backoff there is no
    -- agent run to abort, so the precise abort_retry command is sent instead
    -- (it only cancels the backoff sleep, matching the TUI's retry escape
    -- handler), and a running compaction is cancelled through compact_abort.
    -- Decide synchronously: by the time the scheduled callback runs the retry
    -- may already have transitioned into streaming.
    if self._abort_esc_at then
        self:_disarm_abort_esc()
        local target = self._compacting and "compaction" or nil
        if not target then
            target = (self._retrying and not self._streaming) and "retry" or "agent"
        end
        vim.schedule(function()
            if target == "compaction" then
                require("pi").compact_abort()
            elseif target == "retry" then
                require("pi").abort_retry()
            else
                require("pi").abort()
            end
        end)
        return
    end
    -- First press -> arm, show the hint, and schedule an automatic disarm.
    self._abort_esc_at = vim.uv.now()
    if self._abort_esc_timer then
        self._abort_esc_timer:stop()
        self._abort_esc_timer:close()
    end
    local timeout = cfg.timeout or 1500
    self._abort_esc_timer = assert(vim.uv.new_timer())
    self._abort_esc_timer:start(
        timeout,
        0,
        vim.schedule_wrap(function()
            self:_disarm_abort_esc()
        end)
    )
    self:_sync_abort_hint()
end

--- Clear the transient "Aborted" overlay notice and stop its timer.
function Chat:_clear_aborted_notice()
    if self._aborted_notice_timer then
        self._aborted_notice_timer:stop()
        self._aborted_notice_timer:close()
        self._aborted_notice_timer = nil
    end
    self._prompt:statusline():clear_aborted_notice()
end

--- Show a transient "Aborted" confirmation in the statusline center for ~2s,
--- so the user gets clear feedback that the turn was aborted.
function Chat:_show_aborted_notice()
    self:_clear_aborted_notice()
    self._prompt:statusline():set_aborted_notice("Aborted")
    self._aborted_notice_timer = assert(vim.uv.new_timer())
    self._aborted_notice_timer:start(
        2000,
        0,
        vim.schedule_wrap(function()
            self:_clear_aborted_notice()
        end)
    )
end

---@return boolean
function Chat:is_compacting()
    return self._compacting
end

--- Leaving the compaction state disarms the gesture, so a half-pressed
--- gesture cannot bleed into whatever runs next (same rule as `set_retrying`).
---@param compacting boolean
function Chat:set_compacting(compacting)
    if self._compacting == compacting then
        return
    end
    self._compacting = compacting
    if not compacting then
        self:_disarm_abort_esc()
    end
end

---@param text string
---@return boolean
function Chat:_is_extension_command(text)
    if not text:match("^%s*/") then
        return false
    end
    local name = text:match("^%s*/([^%s]+)")
    if not name then
        return false
    end
    for _, command in ipairs(CommandsCache.list()) do
        if command.name == name and command.source == "extension" then
            return true
        end
    end
    return false
end

---@param entry pi.CompactionQueuedMessage
---@param command_type "prompt"|"steer"|"follow_up"
---@return boolean
function Chat:_send_compaction_entry(entry, command_type)
    ---@type pi.RpcCommand
    local cmd = { type = command_type, message = entry.expanded }
    if entry.images and #entry.images > 0 then
        cmd.images = entry.images
    end
    return self._agent.send(cmd) ~= false
end

---@param entry pi.PendingQueueEntry|pi.CompactionQueuedMessage
function Chat:_remember_flushed_queue_entry(entry)
    self._flushed_queue_entries[#self._flushed_queue_entries + 1] = {
        queue_type = entry.queue_type or entry.mode,
        text = entry.text,
        expanded_text = entry.expanded_text or entry.expanded,
        image_count = entry.image_count,
    }
end

---@param entry pi.CompactionQueuedMessage
function Chat:_ensure_pending_compaction_entry(entry)
    self._history:remove_pending_queue_entry(entry.expanded)
    self._history:add_pending_queue_entry(entry.mode, entry.text, entry.expanded, entry.image_count, entry.images)
end

---@param mode "steer"|"follow_up"
function Chat:_queue_compaction_message(mode)
    local text = self._prompt:text()
    local image_count = self._attachments:count()
    if text == "" and image_count == 0 then
        return
    end

    local hist_store = self:_history_store()
    if hist_store and text ~= "" then
        hist_store:add(text)
    end
    if self._prompt_nav then
        self._prompt_nav:reset()
    end

    if self._zen:is_active() then
        self._zen:exit()
    end

    self._prompt:clear_text()
    local attachments = image_count > 0 and self._attachments:get() or nil
    self._attachments:clear()
    -- Mentions resolve against the session workspace, not Neovim's cwd: a
    -- worktree (or resumed) session must expand `@path` the same way pi does.
    local expanded = Mentions.expand(text, self._cwd)

    if self:_is_extension_command(text) then
        self._history:add_user_message(text, nil, attachments and #attachments or nil)
        self:_send_compaction_entry({ text = text, expanded = expanded, mode = mode, images = attachments }, "prompt")
        return
    end

    local entry = {
        text = text,
        expanded = expanded,
        mode = mode,
        images = attachments,
        image_count = attachments and #attachments or nil,
    }
    self._compaction_queue[#self._compaction_queue + 1] = entry
    self._history:add_pending_queue_entry(mode, text, expanded, entry.image_count, entry.images)
    Notify.info("Queued message for after compaction")
end

---@param will_retry boolean
function Chat:flush_compaction_queue(will_retry)
    if #self._compaction_queue == 0 then
        return
    end

    local queued = self._compaction_queue
    self._compaction_queue = {}

    if will_retry then
        for _, entry in ipairs(queued) do
            self:_ensure_pending_compaction_entry(entry)
            self:_remember_flushed_queue_entry(entry)
            self:_send_compaction_entry(entry, entry.mode)
        end
        return
    end

    local first = table.remove(queued, 1)
    if first then
        self._history:remove_pending_queue_entry(first.expanded)
        self._history:add_user_message(first.text, nil, first.image_count)
        self:_send_compaction_entry(first, "prompt")
    end

    for _, entry in ipairs(queued) do
        self:_ensure_pending_compaction_entry(entry)
        self:_send_compaction_entry(entry, entry.mode)
    end
end

--- Set the workspace cwd this chat's prompt history is scoped to. Called by
--- the session manager right after creation; falls back to the current cwd
--- when never set. Also anchors the prompt's unsent-draft persistence, which
--- is workspace-scoped the same way, and the history's tool-path shortening.
--- Switching workspaces drops the derived prompt-history store and readline
--- cursor (both are per-workspace), and refreshes the history title's
--- worktree badge.
---@param cwd string
function Chat:set_cwd(cwd)
    self._cwd = cwd
    self._prompt:set_workspace(cwd)
    self._history:set_cwd(cwd)
    self._prompt_history = nil
    self._prompt_nav = nil
    self:refresh_worktree()
    self:refresh_branch()
end

--- Get the prompt-history store for this chat, honoring config. History is
--- scoped per workspace (the session cwd). Returns nil when history is
--- disabled so callers can no-op.
---@return pi.PromptHistoryStore?
function Chat:_history_store()
    local cfg = Config.options.prompt and Config.options.prompt.history
    if not cfg or cfg.enabled == false then
        return nil
    end
    if not self._prompt_history then
        local cwd = self._cwd
        if type(cwd) ~= "string" or cwd == "" then
            cwd = vim.fn.getcwd()
        end
        self._prompt_history = PromptHistory.get_for_workspace(cwd, { max = cfg.max })
    end
    return self._prompt_history
end

--- Get this chat's readline navigation cursor (per-chat, so tabs sharing a
--- workspace store don't interfere). Returns nil when history is disabled.
---@return pi.PromptHistoryNav?
function Chat:_history_nav()
    local store = self:_history_store()
    if not store then
        return nil
    end
    if not self._prompt_nav then
        self._prompt_nav = PromptHistory.Nav.new(store)
    end
    return self._prompt_nav
end

--- Current prompt buffer text (untrimmed; used as the draft to stash).
---@return string
function Chat:_prompt_draft()
    local buf = self._prompt:buf()
    if not vim.api.nvim_buf_is_valid(buf) then
        return ""
    end
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

--- Replace the prompt buffer text (e.g. with a recalled history entry) and move
--- the cursor to the end. Sets `_applying_history` so the manual-edit reset
--- autocmd ignores this programmatic change.
---@param text string
function Chat:_set_prompt_draft(text)
    local buf = self._prompt:buf()
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    -- Record what we are about to write so the TextChangedI reset-autocmd can
    -- tell this programmatic edit apart from a manual one (see the autocmd).
    self._last_applied_prompt = text
    -- Defer the buffer edit: <expr> mappings (e.g. <Up>/<Down>) must not
    -- modify the buffer while their expression is being evaluated, or Neovim
    -- silently drops the change. Scheduling is harmless for the plain
    -- <C-p>/<C-n> mappings too.
    vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        local lines = vim.split(text, "\n", { plain = true })
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        local win = self._prompt:win()
        if win then
            local row = math.max(#lines, 1)
            local col = #(lines[row] or "")
            pcall(vim.api.nvim_win_set_cursor, win, { row, col })
        end
    end)
end

--- Recall the previous (older) prompt into the prompt buffer.
---@return boolean handled
function Chat:history_prev()
    local nav = self:_history_nav()
    if not nav then
        return false
    end
    local entry = nav:prev(self:_prompt_draft())
    if entry == nil then
        return false
    end
    self:_set_prompt_draft(entry)
    return true
end

--- Recall the next (newer) prompt, restoring the draft at the present.
---@return boolean handled
function Chat:history_next()
    local nav = self:_history_nav()
    if not nav then
        return false
    end
    local entry = nav:next()
    if entry == nil then
        return false
    end
    self:_set_prompt_draft(entry)
    return true
end

--- Open the file referenced on the history line under the cursor (in an editor
--- window, never a π panel). Returns true when a file was opened.
---@return boolean
function Chat:goto_path_at_cursor()
    return self._history:goto_path_at_cursor()
end

--- Send the current prompt contents as a message.
--- When queue_type is set, the message is added to the pending queue (virtual text)
--- instead of the chat history. It moves to the history when `message_start` arrives.
---@param queue_type "steer"|"follow_up"|nil
function Chat:_send_message(queue_type)
    local text = self._prompt:text()

    -- Direct bash execution (! prefix) runs immediately, independent of
    -- streaming/queue state — mirroring the pi TUI. "!!" excludes the
    -- command's output from the LLM context.
    if text:match("^!") then
        local exclude = text:match("^!!") ~= nil
        local command = vim.trim(text:sub(exclude and 3 or 2))
        if command ~= "" then
            self:_send_bash(text, command, exclude)
            return
        end
    end

    -- A bare "/new" starts a fresh parent conversation locally (mirrors the
    -- TUI's /new). In a sub-session view this returns to the parent first.
    if vim.trim(text) == "/new" then
        self._prompt:clear_text()
        require("pi").new_session()
        return
    end

    -- A bare "/tree" opens the session-tree navigator locally instead of
    -- being sent as a prompt (mirrors the TUI's built-in /tree command).
    if text == "/tree" then
        self._prompt:clear_text()
        require("pi.tree").open()
        return
    end

    -- A bare "/fork" opens the fork picker (new session from a past user
    -- message); a bare "/clone" duplicates the current branch into a new
    -- session. Both are handled locally like /tree — the backend's native
    -- fork/clone RPC commands do the work, but the picker prefill for fork
    -- is frontend-side.
    if text == "/fork" then
        self._prompt:clear_text()
        require("pi.fork").fork()
        return
    end
    if text == "/clone" then
        self._prompt:clear_text()
        require("pi.fork").clone()
        return
    end

    -- A bare `/loop` opens the interactive Loop Builder form, while `/loop ...`
    -- is handled locally with the command-line grammar (start / list / status /
    -- pause / resume / run / stop timed loops). Like the other local commands,
    -- only the prompt text is cleared; attachments are left untouched.
    local trimmed = vim.trim(text)
    if trimmed == "/loop" then
        self._prompt:clear_text()
        local session = require("pi.sessions.manager").get()
        if session then
            require("pi.ui.loop_form").open({ session = session })
        else
            Notify.warn("No active session")
        end
        return
    end
    if trimmed:match("^/loop%s") then
        self._prompt:clear_text()
        local session = require("pi.sessions.manager").get()
        if session then
            require("pi.loop").handle_slash(session, trimmed)
        else
            Notify.warn("No active session")
        end
        return
    end

    -- `/goal ...` is dispatched locally: presentation commands open the panel
    -- or edit form, while start/control subcommands go straight to the backend
    -- extension command over RPC (no optimistic user message: an extension
    -- command is consumed by pi and never becomes conversation content).
    if trimmed == "/goal" or trimmed:match("^/goal%s") then
        local session = require("pi.sessions.manager").get()
        if not session then
            Notify.warn("No active session")
            self._prompt:clear_text()
            return
        end
        local ok, Goal = pcall(require, "pi.goal")
        local handled = false
        if ok and type(Goal) == "table" and type(Goal.handle_slash) == "function" then
            local handled_ok, result = pcall(Goal.handle_slash, session, trimmed)
            handled = handled_ok and result == true
        end
        if handled then
            self._prompt:clear_text()
            return
        end
    end

    if text == "" and self._attachments:count() == 0 then
        return
    end

    -- Record the raw prompt in readline-style history (before mention expansion).
    local hist_store = self:_history_store()
    if hist_store and text ~= "" then
        hist_store:add(text)
    end
    if self._prompt_nav then
        self._prompt_nav:reset()
    end

    -- Exit zen mode before sending so the user returns to normal chat.
    if self._zen:is_active() then
        self._zen:exit()
    end

    self._prompt:clear_text()

    local attachments = self._attachments:count() > 0 and self._attachments:items() or nil
    self._attachments:clear()

    -- Mentions resolve against the session workspace (see _send_message).
    local expanded = Mentions.expand(text, self._cwd)

    local image_count = attachments and #attachments or nil
    ---@type pi.RpcImageContent[]?
    local images = nil
    if attachments and #attachments > 0 then
        images = vim.tbl_map(function(item)
            return { type = "image", data = item.data, mimeType = item.mime }
        end, attachments)
    end
    -- When the vision fallback applies, the bundled extension rewrites the
    -- submission (images -> description marker) before the agent sees it.
    -- Defer the final render until the user-message event arrives and keep a
    -- snapshot to restore the prompt on fast-fail.
    local vision_model = Vision.expects_transform(Config.options, self._model_supports_vision, image_count or 0)

    if queue_type then
        -- Queued message: show in pending area, render in history on delivery
        self._history:add_pending_queue_entry(queue_type, text, expanded, image_count, images)
    elseif vision_model then
        self._history:set_vision_pending({ text = text, image_count = image_count, model = vision_model })
        if not self._streaming and not self._compacting then
            local status_msg = (Config.options.vision or {}).status_message or "Describing images…"
            if status_msg:find("%s", 1, true) then
                status_msg = status_msg:gsub("%%s", function()
                    return vision_model
                end, 1)
            end
            self:set_status({ type = "agent", text = status_msg })
        end
    else
        -- Immediate: render in history now
        self._history:add_user_message(text, nil, image_count)
    end

    if vision_model then
        ---@type pi.VisionInflight
        self._vision_inflight = {
            queue_type = queue_type,
            text = text,
            expanded = expanded,
            attachments = attachments,
        }
    end

    ---@type pi.RpcCommand
    local cmd
    if queue_type == "steer" then
        cmd = { type = "steer", message = expanded }
    elseif queue_type == "follow_up" then
        cmd = { type = "follow_up", message = expanded }
    else
        cmd = { type = "prompt", message = expanded }
    end
    if images then
        cmd.images = images
    end

    -- For queued sends, reconcile the optimistic pending-queue entry with the
    -- backend's disposition once its response arrives. pi >= 1.1.0 reports
    -- `data.disposition` ("queued" / "handled" / "started"); older versions
    -- omit it, in which case the callback is a no-op.
    local on_response = nil
    if queue_type then
        on_response = function(res)
            vim.schedule(function()
                self:_reconcile_queue_disposition(expanded, res)
            end)
        end
    end

    if self._agent.send(cmd, on_response) == false then
        -- The RPC process is gone (or the send failed): never silently drop
        -- the user's message. Undo the optimistic UI state and put the text
        -- and attachments back into the prompt so they can be retried.
        if queue_type then
            self._history:remove_pending_queue_entry(expanded)
        end
        self._vision_inflight = nil
        if vision_model then
            -- Clear the pending preview row / status this path set optimistically.
            self._history:set_vision_pending(nil)
            if not self._streaming and not self._compacting then
                self:set_status(nil)
            end
        end
        self._prompt:set_text(text)
        if attachments and #attachments > 0 then
            self._attachments:restore(attachments)
        end
        Notify.error("Failed to send the message (is the pi process running?) — restored to the prompt")
    else
        -- The ordinary message was actually dispatched (prompt/steer/
        -- follow_up): a visually dismissed `◎ done` must not outlive it.
        -- Local commands and `!bash` never reach this path, and a failed
        -- dispatch (text restored above) must not dismiss. Dismiss is purely
        -- visual (see pi.goal.on_prompt_submitted); the mirror, Goal panel
        -- and loop integration keep the achieved state.
        local ok_goal, Goal = pcall(require, "pi.goal")
        if ok_goal and type(Goal) == "table" and type(Goal.on_prompt_submitted) == "function" then
            local session = nil
            local ok_manager, Sessions = pcall(require, "pi.sessions.manager")
            if ok_manager and type(Sessions) == "table" then
                if self._tab ~= nil and type(Sessions.get_for_tab) == "function" then
                    local got, found = pcall(Sessions.get_for_tab, self._tab)
                    if got and type(found) == "table" then
                        session = found
                    end
                end
                if session == nil and type(Sessions.get) == "function" then
                    local got, found = pcall(Sessions.get)
                    if got and type(found) == "table" then
                        session = found
                    end
                end
            end
            if session ~= nil then
                pcall(Goal.on_prompt_submitted, session)
            end
        end
    end
end

--- Reconcile the optimistic pending-queue entry with pi's response disposition.
---
--- A steer/follow-up is normally queued (`disposition == "queued"`). When pi
--- reports `"handled"` (an input handler consumed the message) or `"started"`
--- (processed immediately), the message never sits in the queue, so drop the
--- optimistic entry: a later `message_start` then renders it as a normal user
--- message, and a consumed message leaves no phantom entry behind. Responses
--- without a `data` table (pi < 1.1.0) are ignored.
---@param expanded string mention-expanded text of the sent message
---@param res pi.RpcEvent
function Chat:_reconcile_queue_disposition(expanded, res)
    local data = res and res.data
    if type(data) ~= "table" then
        return
    end
    local disposition = data.disposition
    if disposition == nil or disposition == "queued" then
        return
    end

    self._history:remove_pending_queue_entry(expanded)
    if self._vision_inflight and self._vision_inflight.expanded == expanded then
        -- The deferred vision preview belongs to this submission; drop it too.
        self._vision_inflight = nil
        self._history:set_vision_pending(nil)
        if not self._streaming and not self._compacting then
            self:set_status(nil)
        end
    end
end

--- Execute a direct bash command (! prefix) via the RPC `bash` command.
--- Output streams into a dedicated history block via bash_execution_update
--- events; the response completes the block.
---@param raw_text string original prompt text (recorded in prompt history)
---@param command string command with the !/!! prefix stripped
---@param exclude boolean exclude the output from the LLM context (!! prefix)
function Chat:_send_bash(raw_text, command, exclude)
    if self._bash_running then
        Notify.warn("A bash command is already running. Press <Esc> to cancel it first.")
        return
    end

    local hist_store = self:_history_store()
    if hist_store then
        hist_store:add(raw_text)
    end
    if self._prompt_nav then
        self._prompt_nav:reset()
    end

    if self._zen:is_active() then
        self._zen:exit()
    end

    if self._attachments:count() > 0 then
        Notify.warn("Attachments are not supported with bash commands; discarding them")
        self._attachments:clear()
    end

    self._prompt:clear_text()

    self._bash_req_counter = self._bash_req_counter + 1
    local req_id = self._tab .. ":bash:" .. self._bash_req_counter
    self._bash_running = true
    self._bash_req_id = req_id

    self._history:on_bash_start(req_id, command, exclude)
    self:set_status({ type = "agent", text = "Running…" })

    ---@type pi.RpcCommand
    local cmd = { type = "bash", id = req_id, command = command }
    if exclude then
        cmd.excludeFromContext = true
    end
    local sent = self._agent.send(cmd, function(res)
        vim.schedule(function()
            self:_on_bash_response(req_id, res)
        end)
    end)
    if not sent then
        self:_on_bash_response(req_id, { type = "response", success = false, error = "Process not running" })
    end
end

--- Complete the bash block for req_id from the RPC response.
---@param req_id string
---@param res pi.RpcEvent
function Chat:_on_bash_response(req_id, res)
    if self._bash_req_id == req_id then
        self._bash_running = false
        self._bash_req_id = nil
    end
    if res.success == false then
        self._history:on_bash_end(req_id, { error = res.error or "Bash command failed" })
    else
        self._history:on_bash_end(req_id, res.data or {})
    end
    if not self._streaming and not self._compacting then
        self:set_status(nil)
    end
end

--- Stream a bash_execution_update chunk into the bash block.
---@param id string?
---@param delta string
function Chat:on_bash_update(id, delta)
    if type(id) ~= "string" then
        return
    end
    self._history:on_bash_output(id, delta)
end

--- Render a bashExecution message from session replay.
---@param msg table
function Chat:on_bash_replay(msg)
    self._history:on_bash_replay(msg)
end

---@return string?
function Chat:active_verb()
    return self._active_verb
end

---@param status pi.Status?
---@param start_time? number Busy-clock start (`vim.uv.hrtime()/1e9`); used on idle→busy.
function Chat:set_status(status, start_time)
    self._history:set_status(status, start_time)
end

--- Re-arm the spinner after a view-switch rebuild without opening a new turn.
---@param verb? string
---@param start_time? number
function Chat:restore_busy(verb, start_time)
    self._streaming = true
    self._retrying = false
    if type(verb) == "string" and verb ~= "" then
        self._active_verb = verb
    elseif not self._active_verb then
        local verbs = Config.random_verbs()
        self._active_verb = verbs[1]
        self._done_verb = verbs[2]
    end
    self:set_status({ type = "agent", text = self._active_verb .. "…" }, start_time)
end

---@param msg string
---@param timestamp? number
---@param image_count? integer
---@param queue_type? "steer"|"follow_up"
---@param loop_meta? { id?: string, iteration?: integer, self_paced?: boolean }
function Chat:add_user_message(msg, timestamp, image_count, queue_type, loop_meta)
    self._history:add_user_message(msg, timestamp, image_count, queue_type, loop_meta)
end

--- Submit a loop-triggered prompt without touching the prompt buffer,
--- attachments or vision state (only called when the session is idle).
---@param text string
---@param meta { loop_id: string, iteration: integer, self_paced?: boolean }
---@param cb? fun(res: pi.RpcEvent)
---@return boolean sent
function Chat:submit_loop_prompt(text, meta, cb)
    if not self._agent or type(self._agent.send) ~= "function" then
        return false
    end
    meta = meta or {}
    local self_paced = meta.self_paced == true
    local expanded = Mentions.expand(text, self._cwd)
    if self_paced then
        local ok, marker = pcall(require, "pi.loop_marker")
        if ok and type(marker) == "table" and type(marker.append_instruction) == "function" then
            expanded = marker.append_instruction(expanded)
        end
    end
    self._history:add_user_message(text, nil, nil, nil, {
        id = meta.loop_id,
        iteration = meta.iteration,
        self_paced = self_paced,
    })
    ---@type pi.RpcCommand
    local cmd = { type = "prompt", message = expanded }
    local called = false
    local sent = self._agent.send(cmd, function(res)
        vim.schedule(function()
            if called then
                return
            end
            called = true
            if cb then
                cb(res)
            end
        end)
    end)
    return sent ~= false
end

--- Push the current loop summary to the statusline; `nil` clears it.
---@param summary pi.LoopSummary?
function Chat:set_loop_summary(summary)
    if not self._prompt or type(self._prompt.statusline) ~= "function" then
        return
    end
    local statusline = self._prompt:statusline()
    if statusline then
        statusline:set_loop_summary(summary)
    end
end

--- Push the current goal summary to the statusline; `nil` clears it.
---@param summary pi.GoalSummary?
function Chat:set_goal_summary(summary)
    if not self._prompt or type(self._prompt.statusline) ~= "function" then
        return
    end
    local statusline = self._prompt:statusline()
    if statusline then
        statusline:set_goal_summary(summary)
    end
end

--- Render a vision description block (replay path).
---@param model_ref string
---@param description string
function Chat:add_vision_block(model_ref, description)
    self._history:add_vision_block(model_ref, description)
end

---@param replaying boolean
function Chat:set_replaying(replaying)
    self._history._replaying = replaying
    -- Pause render-markdown while replaying: it would otherwise re-render the
    -- whole buffer on every edit (hundreds of edits during a large session
    -- load), which is O(n^2) and hangs loading. On completion, re-enable and
    -- render once.
    local buf = self._history:buf()
    if replaying then
        Render.pause_history(buf)
    else
        Render.resume_history(buf)
    end
end

--- Revive the tail grouped run as the live open run after a live view rebuild
--- replayed an in-flight tool call. Returns true when a run was revived.
---@return boolean
function Chat:revive_inflight_run()
    return self._history:revive_inflight_run()
end

---@param timestamp? number
---@param start_time? number Session run clock; keeps elapsed continuous across view-switch restore.
function Chat:on_agent_start(timestamp, start_time)
    self._streaming = true
    -- The retry backoff is over: this is a real streaming run again, so the
    -- abort gesture must target the run (abort), not the backoff (abort_retry).
    self._retrying = false
    self._last_turn_stop_reason = nil
    self:_clear_aborted_notice()
    self._assistant_block_open = false
    self._assistant_message_header_rendered = false
    self._assistant_tool_only_header_rendered = false
    self._assistant_message_timestamp = timestamp
    local verbs = Config.random_verbs()
    self._active_verb = verbs[1]
    self._done_verb = verbs[2]
    self:set_status({ type = "agent", text = verbs[1] .. "…" }, start_time)
end

function Chat:_ensure_assistant_block_open()
    if self._assistant_block_open then
        self._assistant_message_header_rendered = true
        return
    end
    self._history:on_agent_start(self._assistant_message_timestamp)
    self._assistant_block_open = true
    self._assistant_message_header_rendered = true
end

---@param delta string
function Chat:on_text_delta(delta)
    if not self._assistant_block_open and not delta:match("%S") then
        return
    end
    self:_ensure_assistant_block_open()
    self._assistant_tool_only_header_rendered = false
    self._history:on_text_delta(delta)
end

---@param entries pi.PendingQueueEntry[]
---@param text string
---@return pi.PendingQueueEntry?
function Chat:_remove_queue_entry(entries, text)
    for i, entry in ipairs(entries) do
        if entry.expanded_text == text then
            return table.remove(entries, i)
        end
    end
    return nil
end

---@param text string
---@return pi.PendingQueueEntry?
function Chat:_remove_flushed_queue_entry(text)
    return self:_remove_queue_entry(self._flushed_queue_entries, text)
end

---@param text string
---@return pi.PendingQueueEntry?
function Chat:_remove_replay_flushed_queue_entry(text)
    return self:_remove_queue_entry(self._replay_flushed_queue_entries, text)
end

function Chat:preserve_flushed_queue_for_rebuild()
    self._replay_flushed_queue_entries = { unpack(self._flushed_queue_entries) }
end

function Chat:clear_for_compaction_rebuild()
    self:preserve_flushed_queue_for_rebuild()
    local replay_flushed_queue_entries = self._replay_flushed_queue_entries
    local compaction_queue = self._compaction_queue
    -- The rebuild clears the history, but the agent run itself continues
    -- afterwards (pi emits another agent_start after compaction_end). Keep
    -- the verb and the busy-status timing across the rebuild so
    -- restore_active_agent_status can re-arm the spinner without restarting
    -- the elapsed counter (issue #93).
    local active_verb = self._active_verb
    local done_verb = self._done_verb
    local status_text = self._history._status_text
    local status_start_time = self._history._status_start_time
    self:clear()
    self._active_verb = active_verb
    self._done_verb = done_verb
    self._history._status_text = status_text
    self._history._status_start_time = status_start_time
    self._compacting = true
    self._replay_flushed_queue_entries = replay_flushed_queue_entries
    self._compaction_queue = compaction_queue
end

---@param rate? pi.TurnRateSummary Output tokens and decode seconds summed over the
---       run's assistant messages; nil when nothing was measured (replay, an
---       aborted stream, a provider that reports no usage).
---@param opts? { seal_run?: boolean } `seal_run = false` keeps the grouped run
---       open across a mid-turn replay assistant-message boundary.
function Chat:on_agent_end(rate, opts)
    self._streaming = false
    self:_disarm_abort_esc()
    self._assistant_block_open = false
    self._assistant_message_header_rendered = false
    self._assistant_tool_only_header_rendered = false
    self._assistant_message_timestamp = nil
    -- Flush any remaining pending queue entries into the history.
    -- Normally they are moved on message_start, but if the agent ends
    -- without delivering them (e.g. abort), render them now so they
    -- don't silently vanish.
    local pending_queue = self._history:get_pending_queue()
    for _, entry in ipairs(pending_queue) do
        self:_remember_flushed_queue_entry(entry)
        self._history:add_user_message(entry.text, nil, entry.image_count, entry.queue_type)
    end
    self._history:clear_pending_queue()

    local stop_reason = self._last_turn_stop_reason
    local completion_text = self._done_verb
    local force_completion = false
    if stop_reason == "aborted" then
        completion_text = "Aborted"
        force_completion = true
    elseif stop_reason == "error" then
        completion_text = "Failed"
        force_completion = true
    end

    self._active_verb = nil
    self._done_verb = nil
    self._last_turn_stop_reason = nil

    self._history:on_agent_end(completion_text, {
        force_completion = force_completion,
        stop_reason = stop_reason,
        rate = rate,
        seal_run = opts and opts.seal_run,
    })
    self:set_status(nil)

    -- The turn is over: files are final, so refresh the badge now and drop any
    -- debounced refresh queued by the turn's tools.
    cancel_timer(self._worktree_timer)
    self._worktree_timer = nil
    self:refresh_worktree()
    -- Branch fallback: a filesystem that cannot watch `HEAD` (network mount,
    -- some WSL setups) still catches a checkout run by the turn's tools here.
    self:refresh_branch()

    -- Clear, eye-catching confirmation that the turn was aborted.
    if stop_reason == "aborted" then
        self:_show_aborted_notice()
    end

    local attention_config = Config.options.attention
    if attention_config and attention_config.notify_on_completion and Attention.should_notify_on_completion(self) then
        Attention.notify(self._tab, "Agent finished - waiting for your input", vim.log.levels.INFO)
    end
end

--- Handle queue_update events: reconcile the pending queue display with
--- pi's authoritative queue state (steer/follow-up queues). Payload shape:
--- `{ steering: string[], followUp: string[] }` (expanded message texts).
---@param msg pi.RpcEvent
function Chat:on_queue_update(msg)
    if self._queue_sync_paused then
        return
    end
    -- Treat compaction as active: compaction-held entries are displayed in
    -- the pending queue but only sent to pi after compaction ends, so pi's
    -- payload legitimately lacks them until then.
    self._history:sync_pending_queue(msg.steering, msg.followUp, self._streaming or self._compacting)
end

--- Handle message_start events. When a user message arrives and matches
--- a pending queue entry, move it from the queue into the chat history.
---@param msg pi.RpcEvent
function Chat:on_message_start(msg)
    local message = msg.message
    if not message then
        return
    end

    -- Custom extension messages (role="custom", e.g. the bg-tasks
    -- extension's pi2_bg_task pushes) never render: no block, no state.
    -- They are consumed upstream by the session pipeline.
    if message.role == "custom" then
        return
    end

    if message.role == "user" then
        -- Extract text and attachments from the user message content
        local text = ""
        local image_count = 0
        if type(message.content) == "string" then
            text = message.content
        elseif type(message.content) == "table" then
            for _, part in ipairs(message.content) do
                if type(part) == "string" then
                    text = text .. part
                elseif type(part) == "table" and part.type == "text" then
                    text = text .. (part.text or "")
                elseif type(part) == "table" and part.type == "image" then
                    image_count = image_count + 1
                end
            end
        end
        local parsed = Vision.parse(text)
        if parsed.model then
            -- Vision-transformed delivery: the extension replaced the images
            -- with a description marker. Render the original text plus a
            -- dedicated vision block, then settle the pending state.
            self._vision_inflight = nil
            self._history:set_vision_pending(nil)
            if not self._streaming and not self._compacting then
                self:set_status(nil)
            end
            local entry = self._history:remove_pending_queue_entry(text)
                or self:_remove_replay_flushed_queue_entry(text)
            self._history:add_user_message(
                entry and entry.text or parsed.text,
                nil,
                nil,
                entry and entry.queue_type or nil
            )
            self._history:add_vision_block(parsed.model, parsed.description or "")
            self:_remove_flushed_queue_entry(text)
            return
        end

        -- A transform was predicted but the message arrived untransformed
        -- (extension not loaded, model changed, ...): settle the pending
        -- state and render the immediate send that was deferred.
        if self._vision_inflight then
            local inflight = self._vision_inflight
            self._vision_inflight = nil
            self._history:set_vision_pending(nil)
            if not self._streaming and not self._compacting then
                self:set_status(nil)
            end
            if not inflight.queue_type then
                self._history:add_user_message(text, nil, image_count > 0 and image_count or nil)
            end
        end

        local entry = self._history:remove_pending_queue_entry(text) or self:_remove_replay_flushed_queue_entry(text)
        if entry then
            self._history:add_user_message(
                entry.text,
                nil,
                image_count > 0 and image_count or entry.image_count,
                entry.queue_type
            )
            self:_remove_flushed_queue_entry(text)
        else
            self:_remove_flushed_queue_entry(text)
        end
    elseif message.role == "assistant" then
        -- Pre-existing message-boundary reset, unchanged by parallel tool
        -- calls (pinned by tests/parallel_tools_wiring_spec.lua): the next
        -- assistant message opens its own block, so its first text delta —
        -- e.g. continuation prose after the previous message's tool blocks —
        -- gets a header of its own. `_assistant_tool_only_header_rendered` is
        -- deliberately NOT reset here: it latches "the header above this run
        -- of tool blocks is already drawn", so consecutive tool-only messages
        -- keep sharing one header.
        self._assistant_block_open = false
        self._assistant_message_header_rendered = false
        self._assistant_message_timestamp = message.timestamp
    end
end

--- Handle message_end events.  When an assistant message ends with
--- stopReason "aborted" or "error", mark all pending tool blocks as
--- errored so they don't hang open forever.
--- Also updates status line context usage from assistant message usage.
---@param msg pi.RpcEvent
function Chat:on_message_end(msg)
    local message = msg.message
    if not message or message.role == "custom" then
        return
    end
    if message.role ~= "assistant" then
        return
    end

    local stop = message.stopReason

    -- Accumulate usage stats (skip aborted/errored messages —
    -- they may have zero or stale usage, matching TUI's estimateContextTokens).
    if stop ~= "aborted" and stop ~= "error" and type(message.usage) == "table" then
        self._prompt:statusline():add_usage(message.usage)
    end

    if stop == "aborted" or stop == "error" then
        self._last_turn_stop_reason = stop

        local error_message
        if stop == "aborted" then
            error_message = "[aborted] Operation aborted"
        else
            error_message = message.errorMessage or "Error"
        end
        self._history:mark_pending_tools_errored(error_message)

        local has_tool_calls = false
        if type(message.content) == "table" then
            for _, part in ipairs(message.content) do
                if type(part) == "table" and part.type == "toolCall" then
                    has_tool_calls = true
                    break
                end
            end
        end
        if stop == "error" and not has_tool_calls then
            self._history:on_error(error_message)
        end
    end
    self._assistant_block_open = false
end

--- Update status line state (model, thinking level) from get_state response.
---@param data table
function Chat:update_state(data)
    self._prompt:statusline():update_state(data)
    local model = data.model
    if type(model) == "table" and type(model.input) == "table" then
        self._model_supports_vision = vim.tbl_contains(model.input, "image")
    else
        self._model_supports_vision = nil
    end
end

--- Push the compaction budget (the distance to pi's automatic compaction
--- threshold, see `pi.CompactionBudget`) to the status line; `nil` clears it.
---@param budget pi.CompactionBudget?
function Chat:set_compaction_budget(budget)
    local statusline = self._prompt and self._prompt:statusline()
    if not statusline then
        return
    end
    statusline:set_compaction_budget(budget)
end

--- Push the provider disambiguation suffix to the statusline model component.
--- Keyed by provider/id: a suffix computed for a model that is no longer
--- active is dropped by the statusline. Called by the session manager after
--- it reconciles the backend model list with the current model.
---@param provider string
---@param id string
---@param suffix string?
function Chat:set_model_ambiguity_for(provider, id, suffix)
    self._prompt:statusline():set_model_ambiguity_for(provider, id, suffix)
end

--- Handle a vision-extension fast-fail: tear down the pending state and
--- restore the prompt text and attachments so the user can retry.
---@param reason string
function Chat:_on_vision_failure(reason)
    local inflight = self._vision_inflight
    self._vision_inflight = nil
    self._history:set_vision_pending(nil)
    if not self._streaming and not self._compacting then
        self:set_status(nil)
    end
    if not inflight then
        return
    end
    if inflight.queue_type then
        -- Queued submission are rendered from the pending queue; drop the
        -- entry that never delivered.
        self._history:remove_pending_queue_entry(inflight.expanded)
    end
    if inflight.text ~= "" then
        self._prompt:set_text(inflight.text)
    end
    if inflight.attachments and #inflight.attachments > 0 then
        self._attachments:restore(inflight.attachments)
    end
    Notify.error("Vision fallback failed: " .. reason)
end

--- Accumulate usage stats on the status line (e.g. after session replay).
---@param usage table
function Chat:add_usage(usage)
    self._prompt:statusline():add_usage(usage)
end

--- Forget the current context-window reading, keeping the accumulated totals.
---
--- Called when a replay's last assistant usage predates the latest compaction:
--- that number is the occupancy the compaction freed, not the current context
--- (pi's own `getContextUsage` applies the same rule). The status line renders
--- the unknown state as `?/200k`.
function Chat:clear_context()
    self._prompt:statusline():clear_context()
end

--- Set or clear an extension status value on the status line.
---@param key string
---@param value string? nil to clear
function Chat:set_extension_status(key, value)
    self._prompt:statusline():set_extension_status(key, value)
end

--- Current value of an extension status key on the status line.
---@param key string
---@return string?
function Chat:extension_status(key)
    return self._prompt:statusline():extension_status(key)
end

--- Render a custom block inline in the chat history.
---@param block pi.CustomBlock
function Chat:append_custom_block(block)
    self._history:append_custom_block(block)
end

--- Append ONE dim system-note line to the chat history (the UI-only mirror of
--- a background-task report the model already received).
---@param chunks table[] list of `{text, hl?}` pairs for one line
---@param opts? { gap_above?: boolean, tight_below?: boolean }
function Chat:append_system_note(chunks, opts)
    self._history:append_system_note(chunks, opts)
end

--- Append a compaction summary block to the chat history.
--- `meta` carries the richer record the history renders (reason, token
--- counts, files, retry/invalid markers); a history that does not know it yet
--- simply ignores the extra argument.
---@param summary string
---@param tokens_before integer
---@param meta table?
function Chat:append_compaction_summary(summary, tokens_before, meta)
    self._history:append_compaction_summary(summary, tokens_before, meta)
end

--- Jump to the compaction block that produced `summary`/`tokens_before`.
--- Returns false when there is no history (or a history without the lookup
--- yet) or the block is not on screen.
---@param summary string
---@param tokens_before integer
---@return boolean jumped
function Chat:jump_to_compaction(summary, tokens_before)
    local history = self._history
    local jump = history and history.jump_to_compaction
    if type(jump) ~= "function" then
        return false
    end
    return jump(history, summary, tokens_before) == true
end

--- Re-render the prompt status line.
function Chat:render_statusline()
    self._prompt:statusline():render()
end

--- Refresh prompt title styling when attention state changes.
function Chat:refresh_prompt_attention()
    self._layout:refresh_prompt_attention(require("pi.attention").has_attention(self._tab))
end

--- Reset status line usage stats (new session / clear).
function Chat:reset_usage()
    self._prompt:statusline():reset_usage()
end

---@param opts { sections: pi.StartupSection[], errors?: pi.SystemErrorEntry[] }
function Chat:show_startup_block(opts)
    self._history:show_startup_block(opts)
end

function Chat:clear_placeholder()
    self._history:clear_placeholder()
end

---@param error_message string
---@param opts? pi.ChatErrorOpts
function Chat:on_error(error_message, opts)
    self._history:on_error(error_message, opts)
end

--- Projected view for one loop event, or nil when the session or loop is
--- unknown (the history then falls back to the plain event line). Built from
--- the live snapshot plus the ledger — never from the event's own text, so
--- durations and round outcomes refresh as the ledger records them.
---@param event table
---@return pi.LoopView?
function Chat:_loop_view_for(event)
    local loop_id = type(event) == "table" and type(event.loop_id) == "string" and event.loop_id or nil
    if not loop_id or loop_id == "" then
        return nil
    end
    local ok_sessions, Sessions = pcall(require, "pi.sessions.manager")
    if not ok_sessions or type(Sessions.get_for_tab) ~= "function" then
        return nil
    end
    local ok_session, session = pcall(Sessions.get_for_tab, self._tab)
    if not ok_session or type(session) ~= "table" then
        return nil
    end
    local ok_loop, Loop = pcall(require, "pi.loop")
    if not ok_loop or type(Loop.view) ~= "function" then
        return nil
    end
    local ok_view, view = pcall(Loop.view, session, loop_id)
    if ok_view and type(view) == "table" then
        return view
    end
    return nil
end

---@param event table
function Chat:add_loop_event(event)
    self._history:add_loop_event(event, { view = self:_loop_view_for(event) })
end

--- Loop card under the cursor (history buffer), or nil when the cursor is
--- not on a card. A card's rows all resolve to its loop id, so `gL` and
--- `<CR>` work from anywhere inside the card.
---@param win? integer
---@return string?
function Chat:loop_card_loop_id_at_cursor(win)
    win = win or (self._history and self._history._win)
    if not win or not vim.api.nvim_win_is_valid(win) then
        win = vim.api.nvim_get_current_win()
    end
    if not win or not vim.api.nvim_win_is_valid(win) then
        return nil
    end
    local ok_buf, buf = pcall(vim.api.nvim_win_get_buf, win)
    if not ok_buf or buf ~= self._history:buf() then
        return nil
    end
    local ok_c, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    if not ok_c or type(cursor) ~= "table" then
        return nil
    end
    return self._history:loop_card_loop_id_at(cursor[1] - 1)
end

--- Open the Loop Console; when the cursor is on a loop card, forward that
--- card's loop id so the console locates the same loop.
function Chat:open_loop_console_at_cursor()
    local ok, console = pcall(require, "pi.ui.loop_console")
    if not ok or type(console) ~= "table" or type(console.open) ~= "function" then
        Notify.warn("Loop Console is not available")
        return
    end
    local loop_id = self:loop_card_loop_id_at_cursor()
    local opts = loop_id and { loop_id = loop_id } or nil
    local ok_open, err = pcall(console.open, nil, opts)
    if not ok_open then
        Notify.warn("Failed to open Loop Console: " .. tostring(err))
    end
end

--- Expand/collapse the loop card under the cursor in place. Refreshes the
--- card from the current session's projection so toggling never shows stale
--- round data.
function Chat:toggle_loop_card_at_cursor()
    local loop_id = self:loop_card_loop_id_at_cursor()
    if not loop_id then
        return false
    end
    local view = self:_loop_view_for({ loop_id = loop_id })
    local ok, expanded = self._history:toggle_loop_card(loop_id, view)
    if ok and expanded ~= nil then
        return true
    end
    return false
end

--- Render one neutral notice line in the history (the compaction label as the
--- prefix, `PiCompactionHint`, no alarm rail). For outcomes that are not
--- failures: a cancelled or a finished compaction.
---@param text string
function Chat:add_notice(text)
    self._history:on_error(text, { pad_top = true, pad_bottom = true, notice = true })
end

---@param error_message string
---@param opts? pi.ChatErrorOpts
function Chat:on_system_error(error_message, opts)
    self._history:on_system_error(error_message, opts)
end

---@param tool_name string
---@param tool_call_id string
---@param tool_input? table
---@param opts? { replay?: boolean, started_at?: number }
function Chat:on_tool_start(tool_name, tool_call_id, tool_input, opts)
    -- Nothing here is keyed by "the current tool" — N overlapping starts in one
    -- message just render N rows; only the header is a once-per-run latch
    -- (pre-existing behaviour, pinned by tests/parallel_tools_wiring_spec.lua).
    if not self._assistant_message_header_rendered and not self._assistant_tool_only_header_rendered then
        self:_ensure_assistant_block_open()
        self._assistant_tool_only_header_rendered = true
    end
    self._history:on_tool_start(tool_name, tool_call_id, tool_input, opts)
end

---@param tool_name string
---@param tool_call_id string
---@param result? table
---@param is_error? boolean
---@param opts? { replay?: boolean, ended_at?: number }
function Chat:on_tool_end(tool_name, tool_call_id, result, is_error, opts)
    self._history:on_tool_end(tool_name, tool_call_id, result, is_error, opts)
    -- A tool may have written files, so the worktree badge's dirty/ahead state
    -- is stale now. Debounced: a turn runs many tools.
    self:_schedule_worktree_refresh()
end

---@param tool_name string
---@param tool_call_id string
---@param msg table
function Chat:on_tool_update(tool_name, tool_call_id, msg)
    self._history:on_tool_update(tool_name, tool_call_id, msg)
end

---@param opts? { unmeasured?: boolean, replay?: boolean, started_at?: number, ended_at?: number }
function Chat:on_thinking_start(opts)
    -- A thinking-first turn must open the assistant block before the thinking
    -- event opens a grouped run (or a classic thinking block): otherwise the
    -- label is rendered lazily by the first tool/text and lands BELOW content
    -- that already exists. Grouped mode still labels once per turn via
    -- History._agent_label_rendered; classic labels each assistant message.
    self:_ensure_assistant_block_open()
    self._history:on_thinking_start(opts)
end

---@param delta string
function Chat:on_thinking_delta(delta)
    self._history:on_thinking_delta(delta)
end

function Chat:on_thinking_end()
    self._history:on_thinking_end()
end

function Chat:toggle_thinking()
    self._history:toggle_thinking()
end

--- Toggle the startup block between compact and expanded.
---@param check_cursor? boolean default true; false skips cursor check (for commands)
---@return boolean toggled
function Chat:toggle_startup_block(check_cursor)
    return self._history:toggle_startup_block(check_cursor)
end

--- Toggle all expandable history blocks
---@return boolean changed
function Chat:toggle_history_blocks()
    return self._history:toggle_blocks_expanded()
end

function Chat:clear()
    self._streaming = false
    self._retrying = false
    self:_disarm_abort_esc()
    self:_clear_aborted_notice()
    self._bash_running = false
    self._bash_req_id = nil
    self._compacting = false
    self._assistant_block_open = false
    self._assistant_message_header_rendered = false
    self._assistant_tool_only_header_rendered = false
    self._assistant_message_timestamp = nil
    self._flushed_queue_entries = {}
    self._replay_flushed_queue_entries = {}
    self._compaction_queue = {}
    self._queue_sync_paused = false
    self._active_verb = nil
    self._done_verb = nil
    self._last_turn_stop_reason = nil
    self._history:clear()
    self._prompt:statusline():reset_usage()
    self._hidden_panels = nil
end

--- Scroll the history window by a number of lines.
---@param direction "up"|"down"
---@param lines? integer lines to scroll (default 15)
function Chat:scroll_history(direction, lines)
    self._history:scroll(direction, lines)
end

--- Scroll the history window to the bottom (most recent message).
function Chat:scroll_history_to_bottom()
    self._history:scroll_to_bottom()
end

--- Scroll the history window to the first agent response in the latest user turn.
function Chat:scroll_history_to_first_agent_response()
    self._history:scroll_to_first_agent_response()
end

--- Scroll the history window to the last agent response in the latest user turn.
function Chat:scroll_history_to_last_agent_response()
    self._history:scroll_to_last_agent_response()
end

--- Jump the history window to the next or previous turn (user message).
---@param direction "next"|"prev"
---@param count? integer turns to move (default 1)
---@return boolean moved
function Chat:goto_turn(direction, count)
    return self._history:goto_turn(direction, count)
end

---@param path string
---@return boolean
function Chat:attach_image(path)
    return self._attachments:add_file(path)
end

---@return boolean
function Chat:attach_from_clipboard()
    return self._attachments:add_from_clipboard()
end

return Chat
