--- File and directory glyphs for @-mention completion and the prompt overlay.
---
--- Resolution order per path:
---   1. a directory entry always gets the directory glyph (no plugin is asked);
---   2. nvim-web-devicons, when it is installed;
---   3. mini.icons, when it is installed;
---   4. the built-in extension table below.
---
--- Both plugins are probed at CALL time (`pcall(require, …)`) and the resolved
--- answer is cached per extension (per file name when there is no extension —
--- devicons keys some icons on the bare name), so loading this module never
--- touches another plugin and every later keystroke is a table lookup. The glyphs themselves are
--- kept as Nerd Font codepoints through `vim.fn.nr2char`, the same idiom as
--- `lua/pi/ui/chat/tools.lua`, so private-use glyphs cannot be lost in an edit.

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

--- Glyph per cache key, filled on first use (never at module load) and cleared
--- by `M._reset`.
---@type table<string, string>
local glyph_cache = {}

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

--- Cache key for a file path: its extension, or the bare file name when it has
--- none. Sharing one entry for every extensionless name would hand `Makefile`'s
--- icon to `.gitignore`.
---@param path string
---@param ext string lowercase extension without the dot, "" when there is none
---@return string
local function cache_key(path, ext)
    if ext ~= "" then
        return ext
    end
    return "!" .. basename(path)
end

--- Ask the installed icon plugins, then fall back to the built-in table.
---@param path string
---@param ext string lowercase extension without the dot, "" when there is none
---@return string
local function resolve(path, ext)
    local ok_devicons, devicons = pcall(require, "nvim-web-devicons")
    if ok_devicons and type(devicons) == "table" and type(devicons.get_icon) == "function" then
        local ok, icon = pcall(devicons.get_icon, basename(path), ext, { default = false })
        if ok and type(icon) == "string" and icon ~= "" then
            return icon
        end
    end
    local ok_mini, mini = pcall(require, "mini.icons")
    if ok_mini and type(mini) == "table" and type(mini.get) == "function" then
        local ok, icon = pcall(mini.get, "file", path)
        if ok and type(icon) == "string" and icon ~= "" then
            return icon
        end
    end
    return EXT_GLYPHS[ext] or FILE_GLYPH
end

--- Resolve the glyph for a path.
---@param path string file path; a directory entry may end with "/"
---@param kind "file"|"dir"
---@return string glyph "" when no glyph applies (never nil)
---@return string? hl_group suggested highlight group: "PiPathIconDir" for a dir, "PiPathIcon" for a file
function M.get(path, kind)
    if kind == "dir" then
        return DIR_GLYPH, "PiPathIconDir"
    end
    local ext = extension(path)
    local key = cache_key(path, ext)
    local glyph = glyph_cache[key]
    if not glyph then
        glyph = resolve(path, ext)
        glyph_cache[key] = glyph
    end
    return glyph, "PiPathIcon"
end

--- Is the icons option on? Read at call time (G20): the option is resolved
--- through `pi.config` every call, never captured at module load.
---@return boolean enabled
function M.enabled()
    return require("pi.config").options.completion.icons ~= false
end

--- Forget every cached plugin answer. Tests only — the cache is per process and
--- only ever re-filled from the same plugins.
function M._reset()
    glyph_cache = {}
end

return M
