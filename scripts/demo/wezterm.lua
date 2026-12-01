-- Capture-only WezTerm config for the pi2.nvim demo assets (scripts/demo/capture.sh).
--
-- It mirrors the author's real terminal look -- CaskaydiaCove Nerd Font at 13pt
-- with a Noto Sans CJK fallback, Tokyo Night, true colour, solid background --
-- but deliberately drops the backdrop image, the window opacity and the tab bar
-- so every pixel is legible. It never reads ~/.config/wezterm and never writes
-- anything: the capture script passes this file with `--config-file`.
--
-- This is a plain Lua chunk WITHOUT the `wezterm` global, so the require below
-- is mandatory (a broken config opens a visible "Configuration Error" window).
local wezterm = require("wezterm")

return {
    font = wezterm.font_with_fallback({
        "CaskaydiaCove Nerd Font",
        "Noto Sans CJK SC",
    }),
    font_size = 13.0,
    color_scheme = "Tokyo Night",
    -- Solid background: no backdrop image, no transparency.
    window_background_opacity = 1.0,
    text_background_opacity = 1.0,
    -- No WezTerm chrome: the screenshots should show nvim, not the terminal.
    enable_tab_bar = false,
    hide_tab_bar_if_only_one_tab = true,
    window_decorations = "NONE",
    window_padding = { left = 8, right = 8, top = 8, bottom = 8 },
    -- A blinking cursor shows up as flicker on the captured frames (llvmpipe
    -- redraws are expensive at 1600x1000), so hold it steady.
    default_cursor_style = "SteadyBlock",
    animation_fps = 1,
    check_for_updates = false,
    automatically_reload_config = false,
}
