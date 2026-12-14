--- File and directory glyphs for @-mention completion and the prompt overlay.
---
--- Resolution order per path:
---   1. a directory entry always gets the directory glyph (no plugin is asked);
---   2. nvim-web-devicons, when it is installed;
---   3. mini.icons, when it is installed;
---   4. the built-in extension table below.
---
--- Both plugins are probed LAZILY — once per probe signature, never at module
--- load and never per key (see the caching policy below) — so loading this
--- module never touches another plugin and every later keystroke is a table
--- lookup. The glyphs themselves are kept as Nerd Font codepoints through
--- `vim.fn.nr2char`, the same idiom as `lua/pi/ui/chat/tools.lua`, so private-use
--- glyphs cannot be lost in an edit.
---
--- Caching policy (three rules, all cheap to state and hard to get wrong):
---
--- * **The key is the basename, never just the extension.** `nvim-web-devicons`
---   is asked `get_icon(basename, ext)`, and it prefers the file NAME over the
---   extension (`package.json` is not `a.json`); `mini.icons` receives the path
---   and matches its own name patterns against it. So the name is part of the
---   answer, and a key of `ext` alone let whichever `.json` was seen first
---   decide the glyph for every other `.json` in the session. Directories never
---   reach the cache at all (they return the built-in folder glyph immediately),
---   so they keep their fast path.
--- * **A fallback answer is cached, but only for the plugin PROBE SIGNATURE it
---   was resolved under.** With a lazy plugin manager the first lookup can happen
---   before `nvim-web-devicons` or `mini.icons` exists, so pinning the built-in
---   fallback for the whole session would hide the plugin forever. Every entry
---   therefore stores two bits — whether each plugin was in `package.loaded` at
---   resolve time — and a lookup re-resolves only when those bits differ from the
---   current ones. That keeps "a plugin loaded later is picked up on the next
---   call" at the cost of two `package.loaded` hash lookups per call, and it never
---   runs `pcall(require, …)` on the hit path: `require` walks `package.path` for
---   a module that is not there (measured 0.09 ms per glyph, and the completion
---   popup asks once per candidate, which was a visible keystroke cost).
--- * **The provider is probed once per signature, not once per key.** The two
---   `pcall(require, …)` probes — and the `package.path` walk they do when neither
---   plugin exists — are hoisted out of the per-key path into `provider_cache`,
---   which holds the resolved module tables (`nil` for a plugin that is absent)
---   for the signature they were probed under. A popup showing 100 filenames it
---   has never seen therefore pays for the probe once; every later new key is a
---   plugin call, not a module search.
---
---   `M.refresh()` drops both caches and is also wired to the lazy.nvim `User
---   PackChanged` event, so a plugin installed mid-session is picked up without
---   any user setup.

local M = {}

---@param cp integer
---@return string
local function nf(cp)
    return vim.fn.nr2char(cp, 1)
end

--- Directory entry glyph (nf-md-folder).
local DIR_GLYPH = nf(0xF024B)

--- Fallback file glyph (nf-md-file-document), also the answer for a path whose
--- extension is unknown or absent.
local FILE_GLYPH = nf(0xF0219)

--- Built-in per-extension glyphs, used when neither icon plugin is installed.
--- Keys are lowercase extensions without the dot; the glyph names are the
--- Nerd Font ones (`nf-dev-*` / `nf-seti-*` / `nf-fa-*`).
---@type table<string, string>
local EXT_GLYPHS = {
    lua = nf(0xE620), -- nf-seti-lua
    md = nf(0xE73E), -- nf-dev-markdown
    json = nf(0xE60B), -- nf-seti-json
    yaml = nf(0xE615), -- nf-seti-config
    yml = nf(0xE615), -- nf-seti-config
    toml = nf(0xE615), -- nf-seti-config
    py = nf(0xE73C), -- nf-dev-python
    js = nf(0xE74E), -- nf-dev-javascript
    ts = nf(0xE628), -- nf-dev-typescript
    sh = nf(0xE795), -- nf-dev-terminal
    go = nf(0xE627), -- nf-dev-go
    rs = nf(0xE7A8), -- nf-dev-rust
    c = nf(0xE61E), -- nf-dev-c
    h = nf(0xE61E), -- nf-dev-c
    cpp = nf(0xE61D), -- nf-dev-cplusplus
    hpp = nf(0xE61D), -- nf-dev-cplusplus
    vim = nf(0xE62B), -- nf-dev-vim
    txt = nf(0xF15C), -- nf-fa-file_text_o
    png = nf(0xF1C5), -- nf-fa-file_image_o
    jpg = nf(0xF1C5),
    jpeg = nf(0xF1C5),
    gif = nf(0xF1C5),
    webp = nf(0xF1C5),
    svg = nf(0xF1C5),
}

--- Glyph per cache key, together with the probe signature it was resolved under
--- so a fallback stays valid exactly as long as the plugin state it saw does.
--- Filled on first use (never at module load) and cleared by `M.refresh` /
--- `M._reset`.
---@type table<string, { glyph: string, signature: integer }>
local glyph_cache = {}

--- Which icon plugins are in `package.loaded` right now, as one small integer:
--- 2 for nvim-web-devicons, 1 for mini.icons, 3 for both, 0 for neither. Two
--- hash lookups, no `require` — the thing that must never happen per call is a
--- `pcall(require, …)`, which walks `package.path` for a module that is absent.
---@return integer signature 0..3
local function probe_signature()
    local loaded = package.loaded
    local devicons = loaded["nvim-web-devicons"] ~= nil and 2 or 0
    local mini = loaded["mini.icons"] ~= nil and 1 or 0
    return devicons + mini
end

--- The icon plugins, resolved ONCE per probe signature and then reused: `nil`
--- stands for "probed and not usable" (absent, or not a table with the entry
--- point we call). Hoisting the probe here is what keeps a first encounter of a
--- key off `package.path` — resolving 100 unseen filenames costs one probe, not
--- 200 module searches. Cleared by `M.refresh` / `M._reset`.
---@type { signature: integer, devicons: table?, mini: table? }?
local provider_cache = nil

--- The provider for the CURRENT plugin state: the cached one when the signature
--- still matches, otherwise a fresh probe (two `pcall(require, …)`) that is cached
--- for the signature probed AFTERWARDS — a `require` here may just have loaded a
--- plugin, and the entry must describe the state it actually reflects, or the
--- next call would probe again.
---@return { signature: integer, devicons: table?, mini: table? }
local function current_provider()
    local signature = probe_signature()
    local cached = provider_cache
    if cached ~= nil and cached.signature == signature then
        return cached
    end
    local ok_devicons, devicons = pcall(require, "nvim-web-devicons")
    if not (ok_devicons and type(devicons) == "table" and type(devicons.get_icon) == "function") then
        devicons = nil
    end
    local ok_mini, mini = pcall(require, "mini.icons")
    if not (ok_mini and type(mini) == "table" and type(mini.get) == "function") then
        mini = nil
    end
    cached = { signature = probe_signature(), devicons = devicons, mini = mini }
    provider_cache = cached
    return cached
end

--- Has the `User PackChanged` hook been installed? Registered on the first file
--- lookup, never at module load (this module may be loaded outside Neovim), and
--- at most once per process.
local refresh_autocmd_installed = false

--- Lowercased extension of the last path segment, without the dot.
--- A dotfile (`.gitignore`) and a path with no dot both have none.
---@param path string
---@return string
local function extension(path)
    local name = path
    if name:sub(-1) == "/" then
        name = name:sub(1, -2)
    end
    local slash = name:find("/[^/]*$")
    if slash then
        name = name:sub(slash + 1)
    end
    local dot = name:find("%.[^.]*$")
    if not dot or dot == 1 then
        return ""
    end
    return name:sub(dot + 1):lower()
end

--- Last path segment, without a trailing slash — devicons keys some icons on
--- the bare filename (`Makefile`, `LICENSE`).
---@param path string
---@return string
local function basename(path)
    local name = path:sub(-1) == "/" and path:sub(1, -2) or path
    local slash = name:find("/[^/]*$")
    return slash and name:sub(slash + 1) or name
end

--- Cache key for a file path: its bare file name, plus the lowercased extension
--- so the two parts of devicons' lookup are both explicit in the key. Keying on
--- the extension alone would hand `package.json`'s icon to `a.json` (devicons
--- prefers the file name); keying on the extensionless name alone would merge
--- `lua` and `a.lua`. Case is preserved on purpose — `Makefile` and `makefile`
--- are different names for the plugins — and the `\0` separator cannot occur in
--- a path, so no two inputs can produce one key.
---@param path string
---@param ext string lowercase extension without the dot, "" when there is none
---@return string
local function cache_key(path, ext)
    return basename(path) .. "\0" .. ext
end

--- Ask the installed icon plugins, then fall back to the built-in table. The
--- provider comes from `current_provider()`, so no `require` happens here.
---@param path string
---@param ext string lowercase extension without the dot, "" when there is none
---@return string glyph always a string, never nil
local function resolve(path, ext)
    local provider = current_provider()
    local devicons = provider.devicons
    if devicons then
        local ok, icon = pcall(devicons.get_icon, basename(path), ext, { default = false })
        if ok and type(icon) == "string" and icon ~= "" then
            return icon
        end
    end
    local mini = provider.mini
    if mini then
        local ok, icon = pcall(mini.get, "file", path)
        if ok and type(icon) == "string" and icon ~= "" then
            return icon
        end
    end
    return EXT_GLYPHS[ext] or FILE_GLYPH
end

--- Install the `User PackChanged` hook that drops the cache once, on the first
--- file lookup. Cheap (a plain flag after the first call) and side-effect free:
--- it only creates one autocmd, and every failure is ignored because the cache
--- still works without it — a plugin loaded mid-session just keeps the fallback
--- until `M.refresh()` runs.
local function ensure_refresh_autocmd()
    if refresh_autocmd_installed then
        return
    end
    refresh_autocmd_installed = true
    if type(vim) ~= "table" or type(vim.api) ~= "table" then
        return
    end
    pcall(vim.api.nvim_create_autocmd, "User", {
        pattern = "PackChanged",
        desc = "pi: re-resolve path icons after a plugin is installed/updated",
        callback = function()
            M.refresh()
        end,
    })
end

--- Resolve the glyph for a path.
---@param path string file path; a directory entry may end with "/"
---@param kind "file"|"dir"
---@return string glyph always a non-empty string (never nil)
---@return string hl_group suggested highlight group: "PiPathIconDir" for a dir, "PiPathIcon" for a file
function M.get(path, kind)
    if kind == "dir" then
        return DIR_GLYPH, "PiPathIconDir"
    end
    ensure_refresh_autocmd()
    local ext = extension(path)
    local key = cache_key(path, ext)
    local cached = glyph_cache[key]
    if cached ~= nil and cached.signature == probe_signature() then
        return cached.glyph, "PiPathIcon"
    end
    local glyph = resolve(path, ext)
    -- Read the signature AFTER resolving: the provider probe `resolve` may have
    -- run can load a plugin, and the entry must record the state it came from.
    glyph_cache[key] = { glyph = glyph, signature = probe_signature() }
    return glyph, "PiPathIcon"
end

--- Is the icons option on? Read at call time (G20): the option is resolved
--- through `pi.config` every call, never captured at module load. A partially
--- built config (or one set up before `pi.setup`) counts as on.
---@return boolean enabled
function M.enabled()
    local opts = require("pi.config").options or {}
    return (opts.completion or {}).icons ~= false
end

--- Forget every cached plugin answer and the probed provider, so the next lookup
--- probes the plugins again. Wired to `User PackChanged`; call it yourself after
--- loading an icon plugin late.
function M.refresh()
    glyph_cache = {}
    provider_cache = nil
end

--- Forget every cached plugin answer and the probed provider. Test hook — same
--- as `M.refresh`.
function M._reset()
    M.refresh()
end

return M
