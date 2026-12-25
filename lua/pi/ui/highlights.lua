local M = {}

M.DIALOG_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiDialogTitle"
M.CHAT_HISTORY_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiChatHistoryFloatTitle"
M.CHAT_PROMPT_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiChatPromptFloatTitle"
M.CHAT_PROMPT_ATTENTION_WINHIGHLIGHT =
    "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiChatPromptFloatAttentionTitle"
M.CHAT_PROMPT_BASH_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiChatPromptFloatBashTitle"
M.CHAT_ATTACHMENTS_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiChatAttachmentsFloatTitle"
M.SESSIONS_LIST_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiSessionsListFloatTitle"
M.TASKS_LIST_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiTasksListFloatTitle"
M.DIFF_REVIEW_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiDiffReviewFloatTitle"
M.GOAL_FORM_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiGoalFormTitle"
M.DIFF_WINHIGHLIGHT = "WinBar:PiDiffWinbar,WinBarNC:PiDiffWinbar"
M.LOOP_FORM_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiLoopFormTitle"
M.LOOP_CONSOLE_WINHIGHLIGHT = "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiLoopConsoleFloatTitle"

--- Clear the Pi* groups we previously installed as defaults.
---
--- Every group below is created with `default = true`, which by design never
--- overrides an existing definition (so a user's own `Pi*` highlight wins). The
--- flip side: on a later `:colorscheme`, `default = true` alone is a no-op for
--- groups that already exist. Legacy colorschemes call `:highlight clear` and
--- wipe them for us, but many modern ones (tokyonight, catppuccin, ...) do not,
--- so the colors would stay frozen at the first theme. Clearing our own
--- default-defined groups here lets the `default = true` calls below re-apply
--- against the new theme, while explicit (non-default) user definitions are
--- left untouched and keep priority.
local function clear_default_groups()
    for name, def in pairs(vim.api.nvim_get_hl(0, { link = false })) do
        if name:sub(1, 2) == "Pi" and def.default then
            vim.api.nvim_set_hl(0, name, {})
        end
    end
end

local function set_defaults()
    clear_default_groups()
    local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
    local title = vim.api.nvim_get_hl(0, { name = "Title", link = false })
    local func = vim.api.nvim_get_hl(0, { name = "Function", link = false })
    local special = vim.api.nvim_get_hl(0, { name = "Special", link = false })
    local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
    local warning = vim.api.nvim_get_hl(0, { name = "WarningMsg", link = false })
    local diagnostic_error = vim.api.nvim_get_hl(0, { name = "DiagnosticError", link = false })
    local diag_info = vim.api.nvim_get_hl(0, { name = "DiagnosticInfo", link = false })
    local diag_hint = vim.api.nvim_get_hl(0, { name = "DiagnosticHint", link = false })
    local diag_warn = vim.api.nvim_get_hl(0, { name = "DiagnosticWarn", link = false })
    local cursorline = vim.api.nvim_get_hl(0, { name = "CursorLine", link = false })
    local diff_add = vim.api.nvim_get_hl(0, { name = "DiffAdd", link = false })
    local diff_delete = vim.api.nvim_get_hl(0, { name = "DiffDelete", link = false })
    local diff_added = vim.api.nvim_get_hl(0, { name = "diffAdded", link = false })
    local diff_removed = vim.api.nvim_get_hl(0, { name = "diffRemoved", link = false })
    local gitsigns_add = vim.api.nvim_get_hl(0, { name = "GitSignsAdd", link = false })
    local gitsigns_delete = vim.api.nvim_get_hl(0, { name = "GitSignsDelete", link = false })

    local user = title
    local agent = func

    -- Themes store the "added/removed" hue in different places: default vim
    -- paints it as the DiffAdd/DiffDelete background, tokyonight exposes it on
    -- diffAdded/GitSignsAdd. Prefer an explicit foreground, then the gitsigns
    -- semantic hue, then the diff background as a last resort, so a diff +/-
    -- sign always reads in the diff's semantic color regardless of theme.
    local function diff_sign_fg(diff, named, gitsign)
        return diff.fg or named.fg or gitsign.fg or diff.bg or comment.fg
    end

    if user.fg then
        vim.api.nvim_set_hl(0, "PiUserMessageLabel", { default = true, fg = user.fg, bold = true })
    end
    if agent.fg then
        vim.api.nvim_set_hl(0, "PiAgentResponseLabel", { default = true, fg = agent.fg, bold = true })
    end
    vim.api.nvim_set_hl(0, "PiDebugLabel", { default = true, fg = normal.bg, bg = comment.fg, bold = true })
    vim.api.nvim_set_hl(
        0,
        "PiStartupLabel",
        { default = true, fg = normal.bg, bg = comment.fg, bold = true, nocombine = true }
    )
    vim.api.nvim_set_hl(0, "PiStartupHint", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiStartupDetail", { default = true, fg = comment.fg, nocombine = true })
    vim.api.nvim_set_hl(0, "PiStartupError", { default = true, fg = diagnostic_error.fg, nocombine = true })
    vim.api.nvim_set_hl(
        0,
        "PiCompactionLabel",
        { default = true, fg = normal.bg, bg = comment.fg, bold = true, nocombine = true }
    )
    vim.api.nvim_set_hl(0, "PiCompactionText", { default = true, fg = comment.fg, italic = true, nocombine = true })
    vim.api.nvim_set_hl(0, "PiCompactionHint", { default = true, fg = comment.fg, italic = true, nocombine = true })
    -- Metadata rows of an expanded compaction block (kept-from id, files, usage):
    -- de-emphasised like the hint, because they annotate the summary rather than
    -- belong to the conversation.
    vim.api.nvim_set_hl(0, "PiCompactionMeta", { default = true, fg = comment.fg, italic = true, nocombine = true })
    -- Rows reporting a failed or repeated compaction (aborted / error / will
    -- retry): the same warning colour the statusline uses.
    vim.api.nvim_set_hl(0, "PiCompactionWarn", { default = true, fg = warning.fg, nocombine = true })
    -- One dim line per background-task report the model already received: a
    -- system remark, not conversation content, so it links to Comment.
    vim.api.nvim_set_hl(0, "PiSystemNote", { default = true, link = "Comment" })
    vim.api.nvim_set_hl(0, "PiMessageDateTime", { default = true, fg = comment.fg })
    -- Delivered steer/follow-up tag: a subdued mark on the message label that
    -- records how the message entered the conversation. Pending queue entries
    -- use PiPendingQueueLabel/Text instead; these apply once delivered.
    vim.api.nvim_set_hl(0, "PiSteerDelivered", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiFollowUpDelivered", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiPendingQueueLabel", { default = true, fg = warning.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiPendingQueueText", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiMessageAttachments", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiUserBody", { default = true, fg = title.fg })
    vim.api.nvim_set_hl(0, "PiErrorRail", { default = true, fg = diagnostic_error.fg })
    vim.api.nvim_set_hl(0, "PiSystemErrorIcon", { default = true, fg = diagnostic_error.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiToolInlineDone", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiThinking", { default = true, fg = special.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiThinkingPreview", { default = true, fg = comment.fg, italic = true })
    -- Thinking levels: fixed TokyoNight accents so the reading is the same on
    -- every theme (each level still owns its highlight group, all overridable).
    vim.api.nvim_set_hl(0, "PiThinkingOff", { default = true, fg = "#565f89" })
    vim.api.nvim_set_hl(0, "PiThinkingMinimal", { default = true, fg = "#7aa2f7" })
    vim.api.nvim_set_hl(0, "PiThinkingLow", { default = true, fg = "#7dcfff" })
    vim.api.nvim_set_hl(0, "PiThinkingMedium", { default = true, fg = "#73daca" })
    vim.api.nvim_set_hl(0, "PiThinkingHigh", { default = true, fg = "#e0af68", bold = true })
    vim.api.nvim_set_hl(0, "PiThinkingXhigh", { default = true, fg = "#ff9e64", bold = true })
    vim.api.nvim_set_hl(0, "PiThinkingMax", { default = true, fg = "#f7768e", bold = true })
    vim.api.nvim_set_hl(0, "PiToolBorder", { default = true, fg = comment.fg })
    -- Subtle background for tool body lines (only when terminal has opaque bg)
    local tool_bg = cursorline.bg
    if tool_bg then
        vim.api.nvim_set_hl(0, "PiToolBody", { default = true, bg = tool_bg })
    else
        vim.api.nvim_set_hl(0, "PiToolBody", { default = true })
    end
    vim.api.nvim_set_hl(0, "PiToolHeader", { default = true, fg = func.fg, bold = true })
    -- Tool input is the agent's "action" — the main body level, so it reads in
    -- normal text color; output/summary/metadata stay Comment to recede.
    vim.api.nvim_set_hl(0, "PiToolCall", { default = true, fg = normal.fg })
    vim.api.nvim_set_hl(0, "PiToolOutput", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiToolStatus", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiToolCollapsed", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiToolError", { default = true, fg = diagnostic_error.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiToolRunning", { default = true, fg = func.fg })
    vim.api.nvim_set_hl(0, "PiWarning", { default = true, fg = warning.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiTableBorder", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiTableHeader", { default = true, bold = true })
    vim.api.nvim_set_hl(0, "PiDiffAdd", { default = true, link = "DiffAdd" })
    vim.api.nvim_set_hl(0, "PiDiffDelete", { default = true, link = "DiffDelete" })
    vim.api.nvim_set_hl(0, "PiDiffLineNr", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(
        0,
        "PiDiffAddSign",
        { default = true, fg = diff_sign_fg(diff_add, diff_added, gitsigns_add), bold = true }
    )
    vim.api.nvim_set_hl(
        0,
        "PiDiffDeleteSign",
        { default = true, fg = diff_sign_fg(diff_delete, diff_removed, gitsigns_delete), bold = true }
    )
    vim.api.nvim_set_hl(0, "PiDebug", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiError", { default = true, fg = diagnostic_error.fg })
    vim.api.nvim_set_hl(0, "PiWelcome", { default = true, fg = agent.fg })
    vim.api.nvim_set_hl(0, "PiWelcomeHint", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiBusy", { default = true, fg = agent.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiBusyTime", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiAbortHint", { default = true, fg = warning.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiAborted", { default = true, fg = warning.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiMention", { default = true, fg = normal.fg, underline = true })
    -- @-mention completion labels: a glyph in the function hue (the directory
    -- glyph takes PiCommand's bold accent so a folder still reads as a folder).
    -- The detail column itself (blink's `labelDetails`, Vim's `menu`) is
    -- highlighted by the completion client, so it needs no group of ours.
    vim.api.nvim_set_hl(0, "PiPathIcon", { default = true, fg = func.fg })
    vim.api.nvim_set_hl(0, "PiPathIconDir", { default = true, fg = func.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiCommand", { default = true, fg = func.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiAttachmentFilename", { default = true, fg = normal.fg })
    vim.api.nvim_set_hl(0, "PiAttachmentIcon", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiAttachmentSize", { default = true, link = "Comment" })

    vim.api.nvim_set_hl(0, "PiChatHistoryWinbar", { default = true, bg = normal.bg })
    vim.api.nvim_set_hl(0, "PiChatHistoryWinbarTitle", { default = true, fg = user.fg, bold = true })
    -- Git worktree badge in the history title (`π 󰙅 name`). Only a linked
    -- worktree is badged; the ⚠ case (session cwd elsewhere, no glyph to show
    -- it) renders plain text in PiStatusLineWarning (no separate group).
    vim.api.nvim_set_hl(0, "PiChatHistoryWorktree", { default = true, fg = title.fg, bold = true, italic = true })
    -- Git branch badge in the history title (`π 󰙅 name  feat/x`), the sibling of
    -- the worktree badge. Dimmer on purpose: the worktree names the checkout (and
    -- stays put), the branch is what moves under you — a `git checkout` inside a
    -- bash tool, or one run in a terminal next to the editor. A detached `HEAD`
    -- shows the short sha, never the word "detached".
    vim.api.nvim_set_hl(0, "PiChatHistoryBranch", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiChatPromptWinbar", { default = true, bg = normal.bg })
    vim.api.nvim_set_hl(0, "PiChatPromptWinbarTitle", { default = true, fg = comment.fg, bg = normal.bg, bold = true })
    vim.api.nvim_set_hl(
        0,
        "PiChatPromptWinbarAttentionTitle",
        { default = true, fg = warning.fg, bg = normal.bg, bold = true }
    )
    vim.api.nvim_set_hl(
        0,
        "PiChatPromptWinbarBashTitle",
        { default = true, fg = warning.fg, bg = normal.bg, bold = true }
    )
    vim.api.nvim_set_hl(0, "PiChatAttachmentsWinbar", { default = true, bg = normal.bg })
    vim.api.nvim_set_hl(
        0,
        "PiChatAttachmentsWinbarTitle",
        { default = true, fg = comment.fg, bg = normal.bg, bold = true }
    )

    vim.api.nvim_set_hl(0, "PiFloat", { default = true, bg = normal.bg })
    vim.api.nvim_set_hl(0, "PiFloatBorder", { default = true, fg = comment.fg, bg = normal.bg })
    vim.api.nvim_set_hl(0, "PiDialogTitle", { default = true, fg = title.fg, bold = true })
    -- Ask float (lua/pi/ui/ask.lua): the short question header / chip row and
    -- option descriptions are muted, the cursored option and its pointer carry
    -- the normal foreground, answered rows read as resolved and unanswered or
    -- cancelled rows as a warning.
    vim.api.nvim_set_hl(0, "PiAskHeader", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiAskOption", { default = true, fg = normal.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiAskAnswer", { default = true, fg = diag_hint.fg })
    vim.api.nvim_set_hl(0, "PiAskCancelled", { default = true, fg = diag_warn.fg })
    vim.api.nvim_set_hl(0, "PiChatHistoryFloatTitle", { default = true, fg = user.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiChatPromptFloatTitle", { default = true, fg = comment.fg, bg = normal.bg })
    vim.api.nvim_set_hl(
        0,
        "PiChatPromptFloatAttentionTitle",
        { default = true, fg = warning.fg, bg = normal.bg, bold = true }
    )
    vim.api.nvim_set_hl(
        0,
        "PiChatPromptFloatBashTitle",
        { default = true, fg = warning.fg, bg = normal.bg, bold = true }
    )
    vim.api.nvim_set_hl(0, "PiBashHeader", { default = true, fg = warning.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiBashOutput", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiChatAttachmentsFloatTitle", { default = true, fg = comment.fg, bg = normal.bg })

    vim.api.nvim_set_hl(0, "PiZen", { default = true, bg = normal.bg })
    vim.api.nvim_set_hl(0, "PiZenBackdrop", { default = true, bg = normal.bg })

    vim.api.nvim_set_hl(0, "PiDiffWinbar", { default = true, bg = agent.fg })
    vim.api.nvim_set_hl(0, "PiDiffWinbarCurrent", { default = true, fg = normal.bg, bold = true })
    vim.api.nvim_set_hl(0, "PiDiffWinbarProposed", { default = true, fg = normal.bg, bold = true })
    vim.api.nvim_set_hl(0, "PiDiffWinbarHint", { default = true, fg = normal.bg })
    vim.api.nvim_set_hl(0, "PiDiffReviewNote", { default = true, fg = warning.fg, italic = true })

    vim.api.nvim_set_hl(0, "PiStatusLine", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiStatusLineAttention", { default = true, fg = warning.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiStatusLineWarning", { default = true, fg = warning.fg })
    vim.api.nvim_set_hl(0, "PiStatusLineError", { default = true, fg = diagnostic_error.fg })
    -- Bar fill in the :PiSessionStats dashboard (cost bars; context bar below
    -- the warn/error thresholds uses PiStatusLineWarning/PiStatusLineError).
    vim.api.nvim_set_hl(0, "PiStatsBar", { default = true, fg = func.fg })

    -- Shared header shell of the side panels (:PiTodo / :PiTasks /
    -- :PiCompactions, lua/pi/ui/panel_header.lua): the title line, its optional
    -- hint and the empty-list placeholder are dim chrome so the panel's own
    -- rows carry the emphasis.
    vim.api.nvim_set_hl(0, "PiPanelTitle", { default = true, fg = comment.fg, bold = false })

    -- Subsession viewer todo rows / footer summary: the same three-state
    -- ✓ / ◐ / ○ semantics as the sessions list (done = ok, in-progress =
    -- busy-amber, pending recedes like a comment).
    vim.api.nvim_set_hl(0, "PiTodoDone", { default = true, link = "DiagnosticOk" })
    vim.api.nvim_set_hl(0, "PiTodoInProgress", { default = true, link = "DiagnosticWarn" })
    vim.api.nvim_set_hl(0, "PiTodoPending", { default = true, link = "Comment" })

    vim.api.nvim_set_hl(0, "PiSessionsListIdle", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiSessionsListDotDim", { default = true, fg = comment.fg, bold = false })
    local diag_ok = vim.api.nvim_get_hl(0, { name = "DiagnosticOk", link = false })
    vim.api.nvim_set_hl(0, "PiSessionsListDone", { default = true, fg = diag_ok.fg or agent.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiSessionsListError", { default = true, fg = diagnostic_error.fg, bold = true })
    -- Busy: yellow blink.
    vim.api.nvim_set_hl(0, "PiSessionsListBusy", { default = true, fg = diag_warn.fg or special.fg, bold = true })
    -- Window-local current-tab marker: agent color over the dot of the
    -- tab's own session — steady while idle; while busy it blinks (the dim
    -- phase falls through to PiSessionsListDotDim), no background.
    vim.api.nvim_set_hl(0, "PiSessionsListCurrent", { default = true, fg = agent.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiSessionsListCompacting", { default = true, fg = special.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiSessionsListExited", { default = true, fg = diagnostic_error.fg })
    -- A session blocked on the `ask` tool: the row waits for the reader, so it
    -- carries its own glyph (󰆆) and a steady colour instead of the busy blink —
    -- the glyph, not the hue, is what separates "needs an answer" from "still
    -- working" (themes disagree on what "orange" means, the icon does not).
    vim.api.nvim_set_hl(0, "PiSessionsListAsk", { default = true, fg = diag_warn.fg or special.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiSessionsListPending", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiSessionsListSpinner", { default = true, fg = special.fg })
    vim.api.nvim_set_hl(0, "PiSessionsListFloatTitle", { default = true, fg = title.fg, bold = true })
    -- Worktree group header (`󰙅 ▾ name · ~/path`, fold arrow included) in
    -- :PiSessions; rows under a group name their worktree in the row body.
    vim.api.nvim_set_hl(0, "PiSessionsListWorktree", { default = true, fg = title.fg, bold = true, italic = true })

    -- Background tasks panel (:PiTasks): running spins in the info hue,
    -- terminal states map to ok/error/warn, and the current-row marker uses
    -- the cursorline background so the active row reads at a glance.
    vim.api.nvim_set_hl(0, "PiTasksListRunning", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiTasksListSpinner", { default = true, link = "PiTasksListRunning" })
    vim.api.nvim_set_hl(0, "PiTasksListSuccess", { default = true, link = "DiagnosticOk" })
    vim.api.nvim_set_hl(0, "PiTasksListFailure", { default = true, link = "DiagnosticError" })
    vim.api.nvim_set_hl(0, "PiTasksListStopped", { default = true, link = "DiagnosticWarn" })
    vim.api.nvim_set_hl(0, "PiTasksListUnknown", { default = true, link = "DiagnosticWarn" })
    if cursorline.bg then
        vim.api.nvim_set_hl(0, "PiTasksListCurrent", { default = true, bg = cursorline.bg, bold = true })
    else
        vim.api.nvim_set_hl(0, "PiTasksListCurrent", { default = true, bold = true })
    end
    vim.api.nvim_set_hl(0, "PiTasksListDotDim", { default = true, link = "Comment" })
    vim.api.nvim_set_hl(0, "PiTasksListFloatTitle", { default = true, fg = title.fg, bold = true })
    -- Preview float: the command/metadata header lines stay dim so the output
    -- tail below them reads as the content.
    vim.api.nvim_set_hl(0, "PiTasksPreviewMeta", { default = true, link = "Comment" })
    -- Timed loops: legacy statusline summary groups (retained for compatibility;
    -- the current statusline emits PiLoopRound*/PiLoopCard*), the history
    -- loop-message label and the Loops panel rows. Running/active maps to the
    -- info hue, paused to warn, failures to error; the current-row groups
    -- mirror the tasks panel so both panels read alike.
    vim.api.nvim_set_hl(0, "PiLoopStatus", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiLoopStatusPaused", { default = true, link = "DiagnosticWarn" })
    vim.api.nvim_set_hl(0, "PiLoopMessageLabel", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiLoopsListRunning", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiLoopsListWaiting", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiLoopsListPaused", { default = true, link = "DiagnosticWarn" })
    vim.api.nvim_set_hl(0, "PiLoopsListFailure", { default = true, link = "DiagnosticError" })
    vim.api.nvim_set_hl(0, "PiLoopsListDotDim", { default = true, link = "Comment" })
    if cursorline.bg then
        vim.api.nvim_set_hl(0, "PiLoopsListCurrent", { default = true, bg = cursorline.bg, bold = true })
    else
        vim.api.nvim_set_hl(0, "PiLoopsListCurrent", { default = true, bold = true })
    end
    -- Compatibility groups from the old Loops preview float (the current task
    -- UI uses the Loop Console instead; retained so existing overrides/tests
    -- keep resolving).
    vim.api.nvim_set_hl(0, "PiLoopsListFloatTitle", { default = true, fg = title.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiLoopsPreviewMeta", { default = true, link = "Comment" })
    -- Session goal: statusline summary, message label and Goal panel section
    -- headers. Active maps to info, paused to warn, achieved to ok, blocked to
    -- error; the message label mirrors the loop label.
    vim.api.nvim_set_hl(0, "PiGoalStatus", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiGoalStatusPaused", { default = true, link = "DiagnosticWarn" })
    vim.api.nvim_set_hl(0, "PiGoalMessageLabel", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiGoalAchieved", { default = true, link = "DiagnosticOk" })
    vim.api.nvim_set_hl(0, "PiGoalBlocked", { default = true, link = "DiagnosticError" })
    vim.api.nvim_set_hl(0, "PiGoalSection", { default = true, link = "Comment" })
    -- Goal edit form (lua/pi/ui/goal.lua): the label column is dim chrome, the
    -- value column carries the normal foreground, the selected row gets the
    -- cursorline background, hints and placeholders recede like a comment, and
    -- an error is the error hue with the label bold (a long message truncates,
    -- so weight has to survive the truncation).
    vim.api.nvim_set_hl(0, "PiGoalFormTitle", { default = true, fg = title.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiGoalFormLabel", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiGoalFormValue", { default = true, fg = normal.fg })
    vim.api.nvim_set_hl(0, "PiGoalFormHint", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiGoalFormError", { default = true, fg = diagnostic_error.fg, bold = true })
    if cursorline.bg then
        vim.api.nvim_set_hl(0, "PiGoalFormSelected", { default = true, bg = cursorline.bg, bold = true })
    else
        vim.api.nvim_set_hl(0, "PiGoalFormSelected", { default = true, bold = true, reverse = true })
    end
    vim.api.nvim_set_hl(0, "PiLoopFormTitle", { default = true, fg = title.fg, bold = true })
    -- Loop task cards in the chat history and grouped loop rows in :PiSessions:
    -- one fixed card vocabulary (title/meta/result/error/warn/muted) plus the
    -- round outcome groups below. Running/info, completed/ok, failed/error,
    -- aborted/warn and interrupted/dim-warn stay distinct, and every row keeps
    -- its own text glyph so state never depends on colour alone.
    vim.api.nvim_set_hl(0, "PiLoopCardTitle", { default = true, fg = title.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiLoopCardMeta", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiLoopCardResult", { default = true, fg = normal.fg })
    vim.api.nvim_set_hl(0, "PiLoopCardError", { default = true, fg = diagnostic_error.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiLoopCardWarn", { default = true, fg = warning.fg })
    vim.api.nvim_set_hl(0, "PiLoopCardMuted", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiLoopRoundRunning", { default = true, link = "DiagnosticInfo" })
    vim.api.nvim_set_hl(0, "PiLoopRoundSuccess", { default = true, link = "DiagnosticOk" })
    vim.api.nvim_set_hl(0, "PiLoopRoundFailed", { default = true, link = "DiagnosticError" })
    vim.api.nvim_set_hl(0, "PiLoopRoundAborted", { default = true, link = "DiagnosticWarn" })
    vim.api.nvim_set_hl(0, "PiLoopRoundInterrupted", {
        default = true,
        fg = diag_warn.fg or warning.fg,
        italic = true,
    })
    -- Loop Console (:PiLoop console) task center: header/section chrome,
    -- selection bar, muted hints and error detail. PiLoopConsoleFloatTitle
    -- styles the float's window title (winhighlight FloatTitle via
    -- LOOP_CONSOLE_WINHIGHLIGHT), unlike PiLoopConsoleTitle below, which is
    -- the in-buffer header row (`Loop Console \u00b7 <session>`).
    vim.api.nvim_set_hl(0, "PiLoopConsoleFloatTitle", { default = true, fg = title.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiLoopConsoleTitle", { default = true, fg = title.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiLoopConsoleMuted", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiLoopConsoleSection", { default = true, fg = func.fg, bold = true })
    if cursorline.bg then
        vim.api.nvim_set_hl(0, "PiLoopConsoleSelected", { default = true, bg = cursorline.bg, bold = true })
    else
        vim.api.nvim_set_hl(0, "PiLoopConsoleSelected", { default = true, bold = true, reverse = true })
    end
    vim.api.nvim_set_hl(0, "PiLoopConsoleError", { default = true, fg = diagnostic_error.fg, bold = true })
    -- Loop Builder form (lua/pi/ui/loop_form.lua): the label column is dim
    -- chrome, the value column carries the normal foreground, the selected row
    -- gets the cursorline background, hints/examples recede like a comment,
    -- errors are the error hue with the label bold (a long backend message
    -- truncates, so weight has to survive the truncation), and the summary lines
    -- of what will start read as the plan rather than as chrome.
    vim.api.nvim_set_hl(0, "PiLoopFormLabel", { default = true, fg = comment.fg })
    vim.api.nvim_set_hl(0, "PiLoopFormValue", { default = true, fg = normal.fg })
    vim.api.nvim_set_hl(0, "PiLoopFormHint", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiLoopFormError", { default = true, fg = diagnostic_error.fg, bold = true })
    if cursorline.bg then
        vim.api.nvim_set_hl(0, "PiLoopFormSelected", { default = true, bg = cursorline.bg, bold = true })
    else
        vim.api.nvim_set_hl(0, "PiLoopFormSelected", { default = true, bold = true, reverse = true })
    end
    vim.api.nvim_set_hl(0, "PiLoopFormSummary", { default = true, fg = agent.fg })
    vim.api.nvim_set_hl(0, "PiDiffReviewFile", { default = true, fg = title.fg, bold = true })
    vim.api.nvim_set_hl(0, "PiDiffReviewHint", { default = true, fg = comment.fg, italic = true })
    vim.api.nvim_set_hl(0, "PiDiffReviewWorktree", { default = true, fg = title.fg, bold = true, italic = true })
    vim.api.nvim_set_hl(0, "PiDiffReviewFloatTitle", { default = true, fg = title.fg, bold = true })
end

function M.setup()
    -- Apply immediately: pi is typically lazy-loaded on demand (e.g. via a
    -- keymap), which happens *after* VimEnter and without a ColorScheme event,
    -- so the autocmds below would otherwise never fire and every Pi* group
    -- would stay undefined (fg = nil → role icons render in the default color).
    -- The autocmds remain to refresh on a later :colorscheme / VimEnter.
    set_defaults()
    vim.api.nvim_create_autocmd({ "ColorScheme", "VimEnter" }, { callback = set_defaults })
end

return M
