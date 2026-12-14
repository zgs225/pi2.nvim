--- GUI observation layer for pi.nvim's GUI automation runs (`GUI`, v1).
---
--- Load it with ONE line — `:luafile <abs path>/gui_lib.lua` — and the whole
--- API is available over RPC before `:Pi` ever ran:
---
---   nvim --server "$SOCK" --remote-expr "execute('luafile $GUI_LIB')"
---   q 'GUI.VERSION'                  --> 1
---   q 'GUI.dump(GUI.menu.snapshot())'
---
--- WHY this file exists: every run script used to carry its own copy of the
--- observers (41 `function H.*` definitions, 30 distinct names, 8 names copied
--- verbatim). The copies drifted: `prompt_buf` meant "first loaded buffer" in one
--- script, "this tab's" in another and "the first" in a third; "label count" was
--- `conceal` here, `inline` there and `both` elsewhere — three numbers, one word,
--- and every one of them could make an assertion green. There is now exactly ONE
--- definition of "what did this frame draw", and it is in this file.
---
--- Rules the reviewers are expected to hold this file to (from the design):
---   P1  Observation only. The ONLY functions that may touch editor state are
---       `prompt.set_lines` / `prompt.clear` / `prompt.focus` /
---       `prompt.insert` and `GUI.redraw`.
---   P2  Return bool / number / string, or a table that `GUI.dump()` renders as
---       one deterministic line of JSON. `nil` means ABSENT — never use `false`
---       to mean absent (`check` compares strings, `false` would read as a value).
---   P3  Every `require` is lazy, inside a function, wrapped in `pcall`; a
---       failure is recorded in `GUI.errors()` / `GUI.missing()` and the function
---       returns its neutral value. Loading before `:Pi`, or with blink not
---       installed, must never throw.
---   P4  Single file, ZERO top-level `require`, no plenary, no `runtimepath`
---       dependency — it is injected by absolute path and may be copied to `$RUN`.
---   P5  Every "is it drawn?" query is WINDOW-gated (visible floating window plus
---       the expected filetype), never buffer-only.
---   P6  A label is ONE extmark that carries conceal AND inline virt_text; the
---       counts in `marks.labels()` keep that single definition.
---   P7  `GUI.VERSION` / `GUI.API_COUNT` are the drift pair: `setup()` re-derives
---       the API length and records a mismatch in `GUI.errors()`; the harness
---       compares `VERSION` against its own constant.
---   P8  Names are `<group>.<verb><noun>()`.
---   P9  Every docstring names the trap it prevents, not just its parameters.

---@class GUI
---@field VERSION integer library version, compared against GUI_LIB_VERSION in gui_harness.sh
---@field API_COUNT integer exact length of `GUI.api()`; a drift here is a failing gate
local GUI = {}

---@alias GUI.Error { fn: string, err: string }

--- One `env.hermetic()` verdict.
---@class GUI.Hermetic
---@field ok boolean every check passed
---@field agent string `PI_CODING_AGENT_DIR` ("" = unset)
---@field history string prompt-history base dir ("" = module unavailable)
---@field draft string draft file path for the current session ("" = unknown)
---@field why string `"; "`-joined reasons `ok` is false ("" when ok)

--- One `marks.labels()` count. The `total`/`both` pair is the invariant: one
--- label is ONE extmark carrying conceal AND inline virt_text.
---@class GUI.MarksLabels
---@field total integer labels: marks carrying inline virt_text and/or conceal
---@field inline integer marks with inline virt_text
---@field conceal integer marks with a conceal range
---@field both integer marks carrying BOTH (a label that was drawn correctly)
---@field mentions integer `PiMention` highlights (a different thing entirely)
---@field texts string[] the inline label texts, in mark order

GUI.VERSION = 1
-- The API surface this file must expose: 11 prompt + 10 menu + 7 pum + 5 marks
-- + 2 session + 5 env + 2 provenance + 3 expect + 7 module mechanisms = 52.
GUI.API_COUNT = 52

local PROMPT_FT = "pi-chat-prompt"
local MENU_FT = "blink-cmp-menu"
local MARKS_NS = "pi-prompt-decorators"

-- ---------------------------------------------------------------------------
-- Degradation bookkeeping (P3)
-- ---------------------------------------------------------------------------

---@type GUI.Error[]
local errors = {}
---@type string[]
local missing = {}
---@type table<string, boolean>
local missing_seen = {}

--- Record a swallowed failure so a degraded run cannot look green.
---
--- The message keeps only its FIRST LINE (a failed `require` appends the whole
--- `package.path` search list) and identical repeats are dropped: `GUI.health()`
--- re-runs every observer, and an unbounded error list drowns the one line that
--- names the real cause.
---@param fn string the observer that degraded
---@param err any the caught error
---@return nil
local function record(fn, err)
    local msg = tostring(err)
    local first = msg:match("^[^\n]*") or msg
    if #first > 200 then
        first = first:sub(1, 197) .. "..."
    end
    for _, e in ipairs(errors) do
        if e.fn == fn and e.err == first then
            return
        end
    end
    errors[#errors + 1] = { fn = fn, err = first }
end

--- Lazy, guarded `require` — the ONLY way this file loads a module (P3/P4).
---@param mod string module name
---@return table? module, or nil when it failed (recorded in `GUI.missing()`)
local function need(mod)
    local ok, m = pcall(require, mod)
    if not ok then
        if not missing_seen[mod] then
            missing_seen[mod] = true
            missing[#missing + 1] = mod
        end
        record("require:" .. mod, m)
        return nil
    end
    if type(m) ~= "table" then
        record("require:" .. mod, "module is " .. type(m) .. ", expected table")
        return nil
    end
    return m
end

-- ---------------------------------------------------------------------------
-- Small guarded primitives
-- ---------------------------------------------------------------------------

--- Filetype of a buffer, "" when the buffer is gone or the read throws.
---@param buf integer
---@return string
local function buf_ft(buf)
    local ok, ft = pcall(function()
        return vim.bo[buf].filetype
    end)
    if ok and type(ft) == "string" then
        return ft
    end
    return ""
end

--- Windows of the current tabpage; every window when the tab query fails.
---@return integer[]
local function win_list()
    local ok_tab, tab = pcall(vim.api.nvim_get_current_tabpage)
    if ok_tab then
        local ok, wins = pcall(vim.api.nvim_tabpage_list_wins, tab)
        if ok and type(wins) == "table" then
            return wins
        end
    end
    local ok_all, wins = pcall(vim.api.nvim_list_wins)
    return ok_all and wins or {}
end

--- Every valid buffer, or `{}` when the API call throws.
---@return integer[]
local function buf_list()
    local ok, bufs = pcall(vim.api.nvim_list_bufs)
    return ok and bufs or {}
end

--- The first loaded buffer with this filetype, nil when there is none.
---@param ft string
---@return integer?
local function buf_of_ft(ft)
    for _, b in ipairs(buf_list()) do
        local ok_loaded, loaded = pcall(vim.api.nvim_buf_is_loaded, b)
        if ok_loaded and loaded and buf_ft(b) == ft then
            return b
        end
    end
    return nil
end

--- First window (in the current tab) whose buffer has this filetype.
---@param ft string
---@return integer? winid
---@return integer? bufnr
local function win_of_ft(ft)
    for _, w in ipairs(win_list()) do
        local ok, b = pcall(vim.api.nvim_win_get_buf, w)
        if ok and buf_ft(b) == ft then
            return w, b
        end
    end
    return nil, nil
end

--- Whether a path lives under a temp directory.
---
--- Checks the runtime's own temp roots (`uv.os_tmpdir`, `$TMPDIR`, `tempname()`'s
--- parent, then `/tmp`) instead of spelling `/tmp` as the only answer: a macOS
--- `$TMPDIR` is under `/var/folders`, and a hard-coded `/tmp` would report every
--- correctly isolated run as polluted.
---@param p string
---@return boolean
local function is_temp(p)
    if type(p) ~= "string" or p == "" then
        return false
    end
    local roots = {}
    local uv = vim.uv or vim.loop
    if uv and uv.os_tmpdir then
        local ok, d = pcall(uv.os_tmpdir)
        if ok and type(d) == "string" then
            roots[#roots + 1] = d
        end
    end
    if type(vim.env.TMPDIR) == "string" and vim.env.TMPDIR ~= "" then
        roots[#roots + 1] = vim.env.TMPDIR
    end
    local ok_t, t = pcall(vim.fn.tempname)
    if ok_t and type(t) == "string" then
        roots[#roots + 1] = vim.fn.fnamemodify(t, ":p:h:h")
    end
    roots[#roots + 1] = "/tmp"
    for _, root in ipairs(roots) do
        root = root:gsub("(.)/+$", "%1")
        if root ~= "" and (p == root or p:sub(1, #root + 1) == root .. "/") then
            return true
        end
    end
    return false
end

--- Element-wise list comparison: "same", or the FIRST difference.
---
--- Compares element by element instead of joining into one string: a joined
--- comparison reports "the lists differ" for a wrong order and cannot tell that
--- apart from a wrong element, and a one-element difference shifts every later
--- index in the joined form.
---@param actual any[]
---@param expected any[]
---@return string "same" or "i=<idx> got=<a> want=<b>"
local function order_of(actual, expected)
    actual = type(actual) == "table" and actual or {}
    expected = type(expected) == "table" and expected or {}
    local n = math.max(#actual, #expected)
    for i = 1, n do
        local got, want = actual[i], expected[i]
        if got ~= want then
            local s = "i=" .. i .. " got=" .. tostring(got)
            if got == nil then
                s = "i=" .. i .. " got=<nil>"
            end
            if want == nil then
                return s .. " want=<nil>"
            end
            return s .. " want=" .. tostring(want)
        end
    end
    return "same"
end

-- ---------------------------------------------------------------------------
-- prompt (11): the prompt buffer/window/text/mode + the four allowed writers
-- ---------------------------------------------------------------------------

---@class GUI.prompt
local prompt = {}

--- Prompt buffer, resolved from its FILETYPE — never from `bufname == "π-prompt"`.
---
--- The bufname is a display string the plugin is free to change (and a resumed
--- session renders it differently); a name-based lookup then returns nil, and
--- every "prompt is empty" assertion silently reads a different buffer.
---@return integer? bufnr
function prompt.buf()
    local _, b = win_of_ft(PROMPT_FT)
    return b or buf_of_ft(PROMPT_FT)
end

--- Window showing the prompt buffer.
---
--- Scans `nvim_list_wins()` for the prompt filetype: `bufwinid(-1)` answers "the
--- window of the CURRENT buffer", which is the history window half the time and
--- makes a focus assertion check the wrong window.
---@return integer? winid
function prompt.win()
    local w = win_of_ft(PROMPT_FT)
    if w then
        return w
    end
    local buf = buf_of_ft(PROMPT_FT)
    if not buf then
        return nil
    end
    local ok, wins = pcall(vim.api.nvim_list_wins)
    if not ok then
        return nil
    end
    for _, win in ipairs(wins) do
        local ok_b, b = pcall(vim.api.nvim_win_get_buf, win)
        if ok_b and b == buf then
            return win
        end
    end
    return nil
end

--- Prompt buffer of THIS tabpage, or nil — no fallback to another tab.
---
--- A multi-fixture run (several chats in one process) needs "the prompt of the
--- tab the keys go to". Falling back to any loaded prompt is how one fixture's
--- assertions end up reading another fixture's buffer, which passes for the wrong
--- reason.
---@return integer? bufnr
function prompt.buf_current_tab()
    local _, b = win_of_ft(PROMPT_FT)
    if b then
        return b
    end
    local ok_tab, tab = pcall(vim.api.nvim_get_current_tabpage)
    if not ok_tab then
        return nil
    end
    for _, b2 in ipairs(buf_list()) do
        if buf_ft(b2) == PROMPT_FT then
            local ok, info = pcall(vim.fn.getbufinfo, b2)
            if ok and type(info) == "table" and info[1] and type(info[1].windows) == "table" then
                for _, w in ipairs(info[1].windows) do
                    local ok_w, wtab = pcall(vim.api.nvim_win_get_tabpage, w)
                    if ok_w and wtab == tab then
                        return b2
                    end
                end
            end
        end
    end
    return nil
end

--- Buffer lines of the prompt (an empty buffer is `{ "" }`, not `{}`).
---
--- "Empty buffer" has two spellings in Neovim (`{}` and `{ "" }`) and
--- `table.concat` of `{}` is "" while `#lines == 0` is the only thing some
--- scripts checked — normalizing to `{ "" }` keeps "one empty line" a fact.
---@return string[]? lines, nil when there is no prompt buffer
function prompt.lines()
    local buf = prompt.buf()
    if not buf then
        return nil
    end
    local ok, lines = pcall(vim.api.nvim_buf_get_lines, buf, 0, -1, false)
    if not ok then
        record("prompt.lines", lines)
        return nil
    end
    if #lines == 0 then
        return { "" }
    end
    return lines
end

--- The prompt text, `""` when there is no prompt buffer.
---@return string
function prompt.text()
    local lines = prompt.lines()
    if not lines then
        return ""
    end
    return table.concat(lines, "\n")
end

--- Whether the prompt holds only whitespace; nil when there is no prompt.
---
--- MUST be re-read every round: the prompt keeps the previous round's draft on
--- purpose (draft restore), so "it was empty before the send" is stale evidence
--- and a test that skips the reset asserts on last round's text.
---@return boolean? empty, nil when there is no prompt buffer
function prompt.empty()
    local lines = prompt.lines()
    if not lines then
        return nil
    end
    return vim.trim(table.concat(lines, "\n")) == ""
end

--- Window/buffer options a completion or conceal assertion compares directly.
---
--- Returns ONE table instead of four RPC round trips (and -1 / "" sentinels
--- instead of nil keys, so `GUI.dump()` stays a stable one-liner).
---@return table {conceallevel, concealcursor, completion, bufnr, winid}
function prompt.options()
    local buf, win = prompt.buf(), prompt.win()
    local o = { bufnr = buf or -1, winid = win or -1, conceallevel = -1, concealcursor = "", completion = "" }
    if win then
        pcall(function()
            o.conceallevel = vim.wo[win].conceallevel
            o.concealcursor = vim.wo[win].concealcursor
            o.completion = vim.wo[win].completion
        end)
    end
    return o
end

--- Replace the prompt text programmatically, cursor at the end (`col` overrides).
---
--- Does NOT fake keystrokes: `nvim_buf_set_lines` fires no TextChangedI, so the
--- decorator extmarks would keep pointing at the old text. The decorator pass is
--- therefore called explicitly — a "typed-looking" prompt whose labels describe
--- the previous line is exactly the artifact this function exists to avoid.
---@param text string new prompt text ("\n"-separated)
---@param col integer? 0-based byte column on the LAST line (default: end of text)
---@return boolean ok
function prompt.set_lines(text, col)
    local buf = prompt.buf()
    if not buf then
        return false
    end
    local lines = vim.split(text or "", "\n", { plain = true })
    if #lines == 0 then
        lines = { "" }
    end
    local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, lines)
    if not ok then
        record("prompt.set_lines", err)
        return false
    end
    local decorators = need("pi.ui.chat.decorators")
    if decorators and type(decorators.update) == "function" then
        local ok_dec, err_dec = pcall(decorators.update, buf)
        if not ok_dec then
            record("prompt.set_lines:decorators", err_dec)
        end
    end
    local win = prompt.win()
    if win then
        local row = #lines
        local last = lines[row] or ""
        local c = col
        if c == nil then
            c = #last
        end
        pcall(vim.api.nvim_win_set_cursor, win, { row, math.max(0, math.min(c, #last)) })
    end
    return true
end

--- Empty the prompt, put the cursor at (1,0) and enter insert.
---
--- Replaces the insert-mode `<C-u>` dance, which does nothing when the window
--- is not focused (the key goes to whatever IS) — the classic "cleared nothing,
--- asserted empty" round.
---@return boolean ok
function prompt.clear()
    local buf = prompt.buf()
    if not buf then
        return false
    end
    local ok, err = pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, { "" })
    if not ok then
        record("prompt.clear", err)
        return false
    end
    local decorators = need("pi.ui.chat.decorators")
    if decorators and type(decorators.update) == "function" then
        pcall(decorators.update, buf)
    end
    local win = prompt.win()
    if win then
        pcall(vim.api.nvim_set_current_win, win)
        pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
    end
    return prompt.insert()
end

--- Focus the prompt window, polling until it really is the current window.
---
--- `pi.focus_chat_prompt()` routes through `vim.schedule` in several paths, so
--- the call returning does NOT mean focus moved; the poll is the assertion.
---@return boolean focused
function prompt.focus()
    local win = prompt.win()
    if not win then
        return false
    end
    local pi = need("pi")
    if pi and type(pi.focus_chat_prompt) == "function" then
        pcall(pi.focus_chat_prompt)
    else
        pcall(vim.api.nvim_set_current_win, win)
    end
    pcall(vim.wait, 500, function()
        return vim.api.nvim_get_current_win() == win
    end, 10)
    local ok_cur, cur = pcall(vim.api.nvim_get_current_win)
    return ok_cur and cur == win
end

--- Enter insert mode in the prompt window, polling until `mode` says so.
---
--- `:startinsert` is deferred by the event loop: a script that types
--- immediately after it sends keys to normal mode (and `<C-u>` then edits the
--- history window). Polling the mode is the only honest confirmation.
---@return boolean inserting
function prompt.insert()
    if not prompt.focus() then
        return false
    end
    local ok = pcall(vim.cmd, "startinsert")
    if not ok then
        return false
    end
    pcall(vim.wait, 500, function()
        return vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
    end, 10)
    return vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
end

GUI.prompt = prompt

-- ---------------------------------------------------------------------------
-- menu (10): the blink.cmp popup, always gated on a real floating window
-- ---------------------------------------------------------------------------

---@class GUI.menu
local menu = {}

--- Drawn menu lines — a floating window with the `blink-cmp-menu` filetype.
---
--- THE window gate (P5). blink's menu buffer is a scratch buffer that KEEPS its
--- lines after the window closes, so a buffer-only query hands you the PREVIOUS
--- round's menu: positive assertions ("INIT.md is offered") go green, and
--- negative ones ("init.lua must not appear") are free. Only a visible float
--- (`relative ~= ""`) that currently shows that filetype counts as "drawn".
---@return string[]? lines, nil when no menu is drawn
function menu.lines()
    local ok, wins = pcall(vim.api.nvim_list_wins)
    if not ok then
        return nil
    end
    for _, win in ipairs(wins) do
        local ok_cfg, cfg = pcall(vim.api.nvim_win_get_config, win)
        if ok_cfg and type(cfg) == "table" and cfg.relative ~= "" then
            local ok_b, b = pcall(vim.api.nvim_win_get_buf, win)
            if ok_b then
                -- NOT `ok_b and pcall(...)`: `and` truncates to one value, so the
                -- second return would be nil and the gate would never match.
                local ok_l, loaded = pcall(vim.api.nvim_buf_is_loaded, b)
                if ok_l and loaded and buf_ft(b) == MENU_FT then
                    local ok_lines, lines = pcall(vim.api.nvim_buf_get_lines, b, 0, -1, false)
                    if ok_lines then
                        return lines
                    end
                end
            end
        end
    end
    return nil
end

--- The two spellings of "is the menu up", plus whether they disagree.
---
--- `window` is the float gate above; `blink` is "some menu buffer still holds
--- text". `agree == false` means content exists with no visible window — the
--- stale-buffer half-truth from P5, reported instead of hidden.
---@return table {window: boolean, blink: boolean, agree: boolean}
function menu.visible()
    local window = menu.lines() ~= nil
    local blink = false
    for _, b in ipairs(buf_list()) do
        if buf_ft(b) == MENU_FT then
            local ok, lines = pcall(vim.api.nvim_buf_get_lines, b, 0, -1, false)
            if ok then
                for _, line in ipairs(lines) do
                    if vim.trim(line) ~= "" then
                        blink = true
                    end
                end
            end
        end
    end
    return { window = window, blink = blink, agree = (not blink) or window }
end

--- Whitespace-split tokens of a menu line.
---
--- The menu pads its columns with spaces, so `line:find("label")` matches the
--- padding and a substring test is not a token test.
---@param line string
---@return string[]
function menu.tokens(line)
    local out = {}
    for tok in tostring(line or ""):gmatch("%S+") do
        out[#out + 1] = tok
    end
    return out
end

--- The label of a menu line — never the glyph, never the kind.
---
--- The drawn row is `<glyph> <label> <kind>`. Taking token 1 makes the icon the
--- label (a Nerd Font glyph then "proves" the row is whatever it is) and taking
--- the last token returns "File". The rule here: skip a leading non-ASCII glyph
--- token only when a label follows it, then the next token is the label.
---@param line string
---@return string label, "" when the line has no tokens
function menu.label(line)
    local toks = menu.tokens(line)
    if #toks == 0 then
        return ""
    end
    local i = 1
    if #toks > 1 and (toks[1]:byte(1) or 0) >= 128 then
        i = 2
    end
    return toks[i] or ""
end

--- Every drawn label, in drawing order.
---@return string[]? labels, nil when no menu is drawn
function menu.labels()
    local lines = menu.lines()
    if not lines then
        return nil
    end
    local out = {}
    for _, line in ipairs(lines) do
        local label = menu.label(line)
        if label ~= "" then
            out[#out + 1] = label
        end
    end
    return out
end

--- Sorted, comma-joined labels — one `check` for a whole menu.
---
--- Comparing the list element-wise costs one check per row and buries the
--- difference; the sorted string is order-independent ("order is blink's
--- frizbee's business, membership is ours") and fits one line of output.
---@return string? labels, nil when no menu is drawn
function menu.labels_sorted()
    local labels = menu.labels()
    if not labels then
        return nil
    end
    table.sort(labels)
    return table.concat(labels, ",")
end

--- Whether the first row is a directory label (`name/`).
---
--- Reads the LABEL, not the line end: the kind name ("Folder") is drawn after
--- the label, so "line ends with /" is false for every directory row and the
--- assertion it feeds is inverted without ever being red.
---@return boolean? dir_first, nil when no menu is drawn
function menu.first_is_dir()
    local lines = menu.lines()
    if not lines then
        return nil
    end
    local label = menu.label(lines[1] or "")
    if label == "" then
        return nil
    end
    return label:sub(-1) == "/"
end

--- How many rows start with a glyph (first non-space codepoint > 127).
---
--- Counts pixels, not intent: "icons are configured" is a config assertion,
--- this answers what the menu actually drew.
---@return integer? rows, nil when no menu is drawn
function menu.icon_rows()
    local lines = menu.lines()
    if not lines then
        return nil
    end
    local n = 0
    for _, line in ipairs(lines) do
        local first = line:match("^%s*(%S)")
        if first and (first:byte(1) or 0) >= 128 then
            n = n + 1
        end
    end
    return n
end

--- First codepoint drawn on the row whose label matches, else -1.
---
--- The icon tests compare codepoints because a glyph assertion written as a
--- `find("")` literal is unreadable in a diff and breaks on any font change.
---@param label string the row's label as `menu.label()` returns it
---@return integer codepoint, -1 when the row/label is absent
function menu.codepoint_of(label)
    local lines = menu.lines()
    if not lines then
        return -1
    end
    for _, line in ipairs(lines) do
        if menu.label(line) == label then
            local rest = line:gsub("^%s+", "")
            local ok_nr, cp = pcall(function()
                return vim.fn.char2nr(vim.fn.strcharpart(rest, 0, 1))
            end)
            if ok_nr and type(cp) == "number" then
                return cp
            end
            return -1
        end
    end
    return -1
end

--- Everything a menu assertion wants, in ONE RPC round trip.
---
--- Ten separate `q` calls describe ten different frames; this is one frame.
---@return table {visible, count, labels, labels_sorted, icons, first_is_dir}
function menu.snapshot()
    local lines = menu.lines()
    return {
        visible = lines ~= nil,
        count = lines and #lines or 0,
        labels = menu.labels() or {},
        labels_sorted = menu.labels_sorted() or "",
        icons = menu.icon_rows() or 0,
        first_is_dir = menu.first_is_dir() == true,
    }
end

GUI.menu = menu

-- ---------------------------------------------------------------------------
-- pum (7): the NATIVE completion popup (completefunc), not blink's
-- ---------------------------------------------------------------------------

---@class GUI.pum
local pum = {}

--- Whether the native popup menu is visible.
---
--- Check this BEFORE reading items: once the popup closes, `complete_info()`
--- returns `{}`, so "no items" cannot be told apart from "the popup is already
--- gone" and a negative assertion is free.
---@return boolean
function pum.visible()
    local ok, v = pcall(vim.fn.pumvisible)
    return ok and v == 1
end

--- The current completion items, `{}` when the popup is not visible.
---
--- Must be read before ANY further key: the popup lives only until the next
--- keystroke, so a script that types a character and then reads items describes
--- a menu that no longer exists.
---@return table[]
function pum.items()
    local ok, info = pcall(vim.fn.complete_info, { "items" })
    if not ok or type(info) ~= "table" or type(info.items) ~= "table" then
        return {}
    end
    return info.items
end

--- The item words, in popup order.
---@return string[]
function pum.words()
    local out = {}
    for _, item in ipairs(pum.items()) do
        if type(item.word) == "string" then
            out[#out + 1] = item.word
        end
    end
    return out
end

--- How many items carry this `kind`.
---
--- Vim has no "folder" completion kind, so the omnifunc advertises directories
--- as `kind == "m"` and files as `"f"`; `"d"` is a macro. Counting by kind is the
--- only way to tell "the directory is offered as a directory" apart from "the
--- directory name appears in the list".
---@param kind string|integer
---@return integer
function pum.count_kind(kind)
    local want = tostring(kind)
    local n = 0
    for _, item in ipairs(pum.items()) do
        if tostring(item.kind) == want then
            n = n + 1
        end
    end
    return n
end

--- Whether EVERY word ending in `/` is a directory item (`kind == "m"`).
---
--- Returns false — not a vacuous true — when the popup holds no directory word
--- at all: "all of the zero directories are directories" would otherwise pass a
--- run that offered no directories.
---@return boolean
function pum.all_slash_m()
    local seen = false
    for _, item in ipairs(pum.items()) do
        local word = item.word
        if type(word) == "string" and word:sub(-1) == "/" then
            seen = true
            if tostring(item.kind) ~= "m" then
                return false
            end
        end
    end
    return seen
end

--- Whether a FILE item exists whose word ends with this extension.
---
--- Requires `kind == "f"`: a directory named `lua/` also "ends with" a suffix
--- match on the bare word, and that false positive hid a missing file entry.
---@param ext string e.g. ".lua"
---@return boolean
function pum.has_ext(ext)
    local e = tostring(ext or "")
    if e == "" then
        return false
    end
    for _, item in ipairs(pum.items()) do
        local word = item.word
        if type(word) == "string" and #word >= #e and word:sub(-#e) == e and tostring(item.kind) == "f" then
            return true
        end
    end
    return false
end

--- Element-wise comparison against an expected word list.
---
--- "same", or `i=<n> got=<word> want=<word>`: a plain concatenated comparison
--- cannot say WHICH element moved, and Neovim preserves the returned order, so
--- order IS the contract here.
---@param expected string[]
---@return string
function pum.order(expected)
    return order_of(pum.words(), expected)
end

GUI.pum = pum

-- ---------------------------------------------------------------------------
-- marks (5): the prompt decorators — labels and mentions are different things
-- ---------------------------------------------------------------------------

---@class GUI.marks
local marks = {}

--- The `pi-prompt-decorators` namespace id, -1 when it was never created.
---@return integer
function marks.ns()
    local ok, spaces = pcall(vim.api.nvim_get_namespaces)
    if not ok or type(spaces) ~= "table" then
        return -1
    end
    local id = spaces[MARKS_NS]
    if type(id) == "number" then
        return id
    end
    return -1
end

--- Raw extmarks of that namespace on the prompt buffer (with details).
---@return table[]
function marks.all()
    local buf, ns = prompt.buf(), marks.ns()
    if not buf or ns < 0 then
        return {}
    end
    local ok, list = pcall(vim.api.nvim_buf_get_extmarks, buf, ns, 0, -1, { details = true })
    if not ok then
        record("marks.all", list)
        return {}
    end
    return list
end

--- Label / mention counts under the ONE definition of "label" (P6).
---
--- A label is ONE extmark that carries BOTH a conceal range and inline
--- virt_text. Splitting it into two marks would make "2 labels" countable as 1
--- (conceal), 2 (marks) or 1 (inline) — three scripts, three numbers, all called
--- "the label count". `total` is the LABEL count, not the mark count, and
--- `both` must equal both `conceal` and `inline` on a correct frame.
---@return GUI.MarksLabels
function marks.labels()
    local out = { total = 0, inline = 0, conceal = 0, both = 0, mentions = 0, texts = {} }
    for _, m in ipairs(marks.all()) do
        local d = m[4] or {}
        local is_inline = d.virt_text ~= nil and d.virt_text_pos == "inline"
        local is_conceal = d.conceal ~= nil
        if is_inline or is_conceal then
            out.total = out.total + 1
            if is_inline then
                out.inline = out.inline + 1
            end
            if is_conceal then
                out.conceal = out.conceal + 1
            end
            if is_inline and is_conceal then
                out.both = out.both + 1
            end
            if is_inline then
                for _, chunk in ipairs(d.virt_text or {}) do
                    if type(chunk[1]) == "string" and chunk[1] ~= "" then
                        out.texts[#out.texts + 1] = chunk[1]
                    end
                end
            end
        elseif d.hl_group == "PiMention" then
            out.mentions = out.mentions + 1
        end
    end
    return out
end

--- How many inline virt_text labels sit on one 0-based row.
---
--- The "cursor line only" reader: a whole-buffer count says a label exists
--- somewhere, this says it is drawn where the cursor is (which is what the
--- conceallevel-dependent label path actually decides per row).
---@param row integer 0-based line index
---@return integer
function marks.inline_on(row)
    local n = 0
    for _, m in ipairs(marks.all()) do
        if m[2] == row then
            local d = m[4] or {}
            if d.virt_text ~= nil and d.virt_text_pos == "inline" then
                n = n + 1
            end
        end
    end
    return n
end

--- How many `PiMention` highlights exist (a different count from labels).
---
--- `PiMention` marks the resolved `@path`; labels are the separate compact
--- rendering of the same mention. Counting mentions as labels (or the reverse)
--- is off by exactly one per mention with no label and stays plausible.
---@return integer
function marks.mentions()
    local n = 0
    for _, m in ipairs(marks.all()) do
        local d = m[4] or {}
        if d.hl_group == "PiMention" then
            n = n + 1
        end
    end
    return n
end

GUI.marks = marks

-- ---------------------------------------------------------------------------
-- session (2) / env (5) / provenance (2) / expect (3)
-- ---------------------------------------------------------------------------

---@class GUI.session
local session = {}

--- Workspace cwd of the current tab's session — the `@path` base of completion.
---
--- NOT Neovim's `getcwd()`: a worktree or resumed session runs elsewhere, and a
--- completion expectation computed from the wrong root asserts on another tree.
---@return string? cwd, nil when this tab has no session
function session.cwd()
    local manager = need("pi.sessions.manager")
    if not manager or type(manager.get) ~= "function" then
        return nil
    end
    local ok, s = pcall(manager.get)
    if not ok or type(s) ~= "table" or type(s.cwd) ~= "string" or s.cwd == "" then
        return nil
    end
    return s.cwd
end

--- How many sessions this tab owns (0 or 1).
---
--- "A chat is open" and "this tab owns a chat" are different questions once a
--- run opens several fixtures; the count keeps 0 from reading as 1.
---@return integer
function session.count()
    local manager = need("pi.sessions.manager")
    if not manager or type(manager.get) ~= "function" then
        return 0
    end
    local ok, s = pcall(manager.get)
    if ok and type(s) == "table" then
        return 1
    end
    return 0
end

GUI.session = session

---@class GUI.env
local env = {}

--- `PI_CODING_AGENT_DIR` as the instance sees it ("" = unset).
---
--- Exported in the launcher's shell is NOT the same as set inside the instance:
--- a launcher that forgets the export leaves the pi process writing to
--- `~/.pi/agent`, and every assertion about isolation then reads the real tree.
---@return string
function env.agent_dir()
    local dir = vim.env.PI_CODING_AGENT_DIR
    if type(dir) ~= "string" then
        return ""
    end
    return dir
end

--- Prompt-history base dir ("" when `pi.prompt_history` is unavailable).
---@return string
function env.history_dir()
    local ph = need("pi.prompt_history")
    if not ph or type(ph.base_dir) ~= "function" then
        return ""
    end
    local ok, dir = pcall(ph.base_dir)
    if not ok or type(dir) ~= "string" then
        return ""
    end
    return dir
end

--- Draft file path for the current session's cwd ("" when unknown).
---@return string
function env.draft_path()
    local draft = need("pi.draft")
    if not draft or type(draft.path_for) ~= "function" then
        return ""
    end
    local ok, path = pcall(draft.path_for, session.cwd())
    if not ok or type(path) ~= "string" then
        return ""
    end
    return path
end

--- Runtime half of the isolation rule: is this instance really hermetic?
---
--- The static rule (`scripts/checks/rules/gui_isolation.py`) can only see that a
--- script SET the variable; this answers whether it took effect inside the
--- instance — the real data dir (`stdpath("data") .. "/pi"`) is the poison, and
--- the `why` string reports every reason so a failed run says which one.
---@return GUI.Hermetic
function env.hermetic()
    local agent = env.agent_dir()
    local history = env.history_dir()
    local draft = env.draft_path()
    local real = vim.fn.stdpath("data") .. "/pi"
    local why = {}
    if agent == "" then
        why[#why + 1] = "PI_CODING_AGENT_DIR unset"
    elseif not is_temp(agent) then
        -- A non-empty agent dir is not enough: pointing it at the real
        -- ~/.pi/agent (or any persistent path) writes the user's session store
        -- while every other check stays green. This is the store G18 protects.
        why[#why + 1] = "agent dir not under the temp dir: " .. agent
    end
    if history == "" then
        why[#why + 1] = "pi.prompt_history unavailable (history base dir unknown)"
    elseif history == real then
        why[#why + 1] = "history is the real data dir: " .. history
    elseif not is_temp(history) then
        why[#why + 1] = "history not under the temp dir: " .. history
    end
    if draft ~= "" and not is_temp(draft) then
        why[#why + 1] = "draft not under the temp dir: " .. draft
    end
    return {
        ok = #why == 0,
        agent = agent,
        history = history,
        draft = draft,
        why = table.concat(why, "; "),
    }
end

--- `env.hermetic().ok` — the FIRST business assertion of every run.
---@return boolean
function env.hermetic_ok()
    return env.hermetic().ok
end

GUI.env = env

---@class GUI.provenance
local provenance = {}

--- Source file of the completion matcher the instance actually loaded.
---
--- `debug.getinfo` because `package.searchpath` does not exist in LuaJIT: the
--- question "which checkout is this instance running?" has to be answered from
--- the loaded chunk, or a run silently asserts against an older worktree.
---@return string path, "" when unavailable
function provenance.source()
    local matcher = need("pi.completion")
    if not matcher or type(matcher.complete_files) ~= "function" then
        return ""
    end
    local info = debug.getinfo(matcher.complete_files, "S")
    if not info or type(info.source) ~= "string" then
        return ""
    end
    local src = info.source
    if src:sub(1, 1) == "@" then
        return src:sub(2)
    end
    return src
end

--- The repository root derived from that source path, nil when it is not a repo.
---@return string? repo_root
function provenance.repo_root()
    local src = provenance.source()
    if src == "" then
        return nil
    end
    local root = src:match("^(.*)/lua/pi/")
    if root and root ~= "" then
        return root
    end
    return nil
end

GUI.provenance = provenance

---@class GUI.expect
local expect = {}

--- What blink should be offered for this `@` prefix (labels, in emit order).
---
--- Built by calling the SAME matcher the source calls, so the expectation cannot
--- drift from the product. Order is reported, never asserted: blink re-sorts
--- with frizbee, so a sorted expectation would fail on a correct frame.
---@param prefix string typed text after `@`
---@return string[]
function expect.labels(prefix)
    local matcher = need("pi.completion")
    if not matcher or type(matcher.complete_files) ~= "function" then
        return {}
    end
    local out = {}
    local ok, err = pcall(matcher.complete_files, prefix or "", function(path, _kind, _is_fuzzy, ctx)
        out[#out + 1] = (type(ctx) == "table" and ctx.label) or path
    end)
    if not ok then
        record("expect.labels", err)
        return {}
    end
    return out
end

--- What the NATIVE `completefunc` should offer for this prefix (words).
---
--- Dynamic providers first, then project files — the omnifunc's own order,
--- because Neovim preserves it. A test that sorted this list would accept a
--- popup whose order the user actually sees wrong.
---@param prefix string typed text after `@`
---@return string[]
function expect.words(prefix)
    local matcher = need("pi.completion")
    if not matcher or type(matcher.complete_providers) ~= "function" then
        return {}
    end
    local out = {}
    local ok, err = pcall(function()
        matcher.complete_providers(prefix or "", function(provider)
            out[#out + 1] = "@" .. tostring(provider.name)
            return {}
        end)
        if type(matcher.complete_files) == "function" then
            matcher.complete_files(prefix or "", function(path)
                out[#out + 1] = "@" .. tostring(path)
                return {}
            end)
        end
    end)
    if not ok then
        record("expect.words", err)
        return {}
    end
    return out
end

--- Element-wise comparison, the generic form of `pum.order`/menu comparisons.
---@param actual table
---@param expected table
---@return string "same" or "i=<n> got=<v> want=<v>"
function expect.order(actual, expected)
    return order_of(actual, expected)
end

GUI.expect = expect

-- ---------------------------------------------------------------------------
-- Mechanisms (7): setup / api / dump / errors / missing / redraw / health
-- ---------------------------------------------------------------------------

local JSON_ESCAPES = {
    ['"'] = '\\"',
    ["\\"] = "\\\\",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
}

--- JSON-quote one string (deterministic, no dependence on `vim.json`).
---@param s string
---@return string
local function json_string(s)
    local body = s:gsub('[%z\1-\31"\\]', function(c)
        return JSON_ESCAPES[c] or string.format("\\u%04x", c:byte())
    end)
    return '"' .. body .. '"'
end

--- JSON-encode one number without locale/precision surprises.
---@param n number
---@return string
local function json_number(n)
    if n ~= n or n == math.huge or n == -math.huge then
        return "null"
    end
    if n == math.floor(n) and math.abs(n) < 1e15 then
        return string.format("%d", n)
    end
    return string.format("%.14g", n)
end

--- Append the JSON form of `v` to `out`.
---@param v any
---@param out string[]
---@return nil
local function encode_into(v, out)
    local t = type(v)
    if v == nil then
        out[#out + 1] = "null"
    elseif t == "boolean" then
        out[#out + 1] = v and "true" or "false"
    elseif t == "number" then
        out[#out + 1] = json_number(v)
    elseif t == "string" then
        out[#out + 1] = json_string(v)
    elseif t == "table" then
        local n = 0
        local array = true
        for k in pairs(v) do
            n = n + 1
            if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
                array = false
            end
        end
        if array and n > 0 then
            for i = 1, n do
                if v[i] == nil then
                    array = false
                end
            end
        end
        if array and n > 0 then
            out[#out + 1] = "["
            for i = 1, n do
                if i > 1 then
                    out[#out + 1] = ","
                end
                encode_into(v[i], out)
            end
            out[#out + 1] = "]"
        elseif n == 0 then
            out[#out + 1] = "{}"
        else
            local keys = {}
            for k in pairs(v) do
                keys[#keys + 1] = k
            end
            table.sort(keys, function(a, b)
                return tostring(a) < tostring(b)
            end)
            out[#out + 1] = "{"
            for i, k in ipairs(keys) do
                if i > 1 then
                    out[#out + 1] = ","
                end
                out[#out + 1] = json_string(tostring(k))
                out[#out + 1] = ":"
                encode_into(v[k], out)
            end
            out[#out + 1] = "}"
        end
    else
        out[#out + 1] = json_string(tostring(v))
    end
end

--- Observable API names, sorted ("group.fn"; mechanisms under the `gui.` group).
---
--- Cached: the surface is fixed at load time, and a re-derived list per call
--- would only make `GUI_API_COUNT` meaningful for one call site.
---@return string[]
function GUI.api()
    if GUI._api then
        return GUI._api
    end
    local names = {}
    for _, group in ipairs({ "prompt", "menu", "pum", "marks", "session", "env", "provenance", "expect" }) do
        local t = GUI[group]
        if type(t) == "table" then
            for fn in pairs(t) do
                if type(fn) == "string" then
                    names[#names + 1] = group .. "." .. fn
                end
            end
        end
    end
    for _, fn in ipairs({ "setup", "api", "dump", "errors", "missing", "redraw", "health" }) do
        names[#names + 1] = "gui." .. fn
    end
    table.sort(names)
    GUI._api = names
    return names
end

--- One deterministic line of JSON — the ONLY form `check` may compare (P2).
---
--- Key order is sorted here on purpose: `vim.json.encode` walks the table's hash
--- order, so the same table could serialize differently between two runs and a
--- string comparison would fail (or pass) for no reason.
---@param v any
---@return string
function GUI.dump(v)
    local out = {}
    encode_into(v, out)
    return table.concat(out)
end

--- Every swallowed failure, in the order it happened.
---@return GUI.Error[]
function GUI.errors()
    return errors
end

--- Every module whose `require` failed (deduplicated, insertion order).
---@return string[]
function GUI.missing()
    return missing
end

--- Sync point before a screenshot: force a full repaint.
---
--- A shot taken before the repaint captures the PREVIOUS frame, which is how a
--- screenshot "proved" a state that the buffer no longer had.
---@return boolean ok
function GUI.redraw()
    local ok, err = pcall(vim.cmd, "redraw!")
    if not ok then
        record("redraw", err)
        return false
    end
    return true
end

--- The whole instance state in ONE RPC round trip (start and end of a run).
---
--- Ten round trips describe ten frames, and a failure report without the state
--- at the moment of failure is a report nobody can triage.
---@return table
function GUI.health()
    local lines = prompt.lines()
    return {
        version = GUI.VERSION,
        api_count = GUI.API_COUNT,
        api_len = #GUI.api(),
        env = env.hermetic(),
        errors = errors,
        missing = missing,
        menu = menu.snapshot(),
        prompt = {
            buf = prompt.buf() or -1,
            win = prompt.win() or -1,
            current_tab = prompt.buf_current_tab() or -1,
            empty = prompt.empty() == true,
            lines = lines or {},
        },
        pum = { visible = pum.visible(), words = pum.words() },
        session = { count = session.count(), cwd = session.cwd() or "" },
        provenance = { repo_root = provenance.repo_root() or "", source = provenance.source() },
    }
end

--- Install `_G.GUI` (and the migration alias `_G.H`) and verify the API surface.
---
--- Idempotent: run scripts may call it, but loading this file by `:luafile`
--- already installs everything, so a second call must be a no-op. The length
--- check is P7's drift alarm: adding a function without updating `API_COUNT`
--- (or the harness's copy) is recorded instead of silently accepted.
---@return boolean ok
function GUI.setup()
    if GUI._installed then
        return true
    end
    GUI._installed = true
    _G.GUI = GUI
    _G.H = GUI
    local n = #GUI.api()
    if n ~= GUI.API_COUNT then
        record("setup", ("API_COUNT drift: api()=%d constant=%d"):format(n, GUI.API_COUNT))
    end
    return true
end

GUI.setup()

-- `:luafile` ignores a chunk's return value, but `dofile(path)` (the unit spec)
-- gets the table without reaching into `_G`.
return GUI
