local Compat = require("pi.compat")
local Cli = require("pi.cli")
local Config = require("pi.config")

local M = {}

---@param bin string
---@return string? version
---@return string? err
local function get_pi_version(bin)
    local output = vim.fn.system({ bin, "--version" })
    if vim.v.shell_error ~= 0 then
        return nil, "failed to run `" .. bin .. " --version`: " .. vim.trim(output)
    end

    local version = Compat.extract_version(output)
    if not version then
        return nil, "could not parse version from `" .. vim.trim(output) .. "`"
    end

    return version, nil
end

--- Check whether a treesitter parser is available.
---@param lang string
---@return boolean
local function has_ts_parser(lang)
    local ok = pcall(vim.treesitter.language.inspect, lang)
    return ok
end

M.check = function()
    vim.health.start("pi.nvim")

    -- ── Neovim version ────────────────────────────────────────────────
    if vim.fn.has("nvim-0.10") == 1 then
        vim.health.ok("Neovim >= 0.10")
    else
        vim.health.error("Neovim >= 0.10 is required", {
            "Upgrade Neovim to 0.10 or newer",
        })
    end

    -- ── pi executable and version ─────────────────────────────────────
    local bin = Cli.bin()
    local pi_version ---@type string?
    local bin_found = vim.fn.executable(bin) == 1
    if bin_found then
        vim.health.ok("`" .. bin .. "` executable found")

        local version, err = get_pi_version(bin)
        pi_version = version
        if not version then
            vim.health.warn("Could not determine pi version: " .. (err or "unknown error"))
        else
            local cmp_min = Compat.compare_versions(version, Compat.min_supported)
            local cmp_validated = Compat.compare_versions(version, Compat.validated)

            if cmp_min == nil or cmp_validated == nil then
                vim.health.warn(
                    "Could not compare pi version `"
                        .. version
                        .. "` against supported range (min="
                        .. Compat.min_supported
                        .. ", validated="
                        .. Compat.validated
                        .. ")"
                )
            elseif cmp_min < 0 then
                vim.health.error(
                    "pi version `" .. version .. "` is older than minimum supported `" .. Compat.min_supported .. "`"
                )
            elseif cmp_validated > 0 then
                vim.health.warn(
                    "pi version `"
                        .. version
                        .. "` is newer than last validated `"
                        .. Compat.validated
                        .. "` (expected to work, but not validated yet)"
                )
            else
                vim.health.ok(
                    "pi version `"
                        .. version
                        .. "` is within supported/validated range (min="
                        .. Compat.min_supported
                        .. ", validated="
                        .. Compat.validated
                        .. ")"
                )
            end
        end
    else
        vim.health.error("`" .. bin .. "` executable not found in PATH", {
            "Install pi from https://pi.dev",
        })
    end

    -- ── Treesitter parsers ────────────────────────────────────────────
    if has_ts_parser("markdown") then
        vim.health.ok("treesitter `markdown` parser found")
    else
        vim.health.info("treesitter `markdown` parser not found (chat history highlighting will be limited)")
    end
    if has_ts_parser("markdown_inline") then
        vim.health.ok("treesitter `markdown_inline` parser found")
    else
        vim.health.info("treesitter `markdown_inline` parser not found (inline markdown highlighting will be limited)")
    end

    -- ── Optional plugins ──────────────────────────────────────────────
    if pcall(require, "img-clip") then
        vim.health.ok("img-clip.nvim found (clipboard image paste)")
    else
        vim.health.info("img-clip.nvim not found (`:PiPasteImage` and clipboard paste interception unavailable)")
    end

    local render_engine = Config.options.render and Config.options.render.engine or "builtin"
    if pcall(require, "render-markdown") then
        vim.health.ok("render-markdown.nvim found")
    elseif render_engine == "render-markdown" then
        vim.health.warn('render-markdown.nvim not found but `render.engine = "render-markdown"` is set', {
            'Install render-markdown.nvim or set `render.engine = "builtin"`',
        })
    else
        vim.health.info(
            'render-markdown.nvim not found (optional, only needed for `render.engine = "render-markdown"`)'
        )
    end

    if pcall(require, "blink.cmp") then
        vim.health.ok("blink.cmp found (prompt completion)")
    else
        vim.health.info("blink.cmp not found (optional, built-in completefunc still works)")
    end

    -- ── Bundled tree extension ────────────────────────────────────────
    local tree_cfg = Config.options.tree or {}
    if tree_cfg.enabled ~= false then
        local tree_path = Cli.tree_extension_path()
        if vim.uv.fs_stat(tree_path) then
            vim.health.ok("bundled tree extension found (`:PiTree`)")
        else
            vim.health.warn("bundled tree extension not found at " .. tree_path, {
                "Reinstall pi2.nvim or set `tree = { enabled = false }` to disable :PiTree",
            })
        end
    end

    -- ── Bundled vision extension ──────────────────────────────────────
    local vision_cfg = Config.options.vision or {}
    if type(vision_cfg.model) == "string" and vision_cfg.model ~= "" then
        local vision_path = Cli.vision_extension_path()
        if vim.uv.fs_stat(vision_path) then
            vim.health.ok("bundled vision extension found (`vision.model = " .. vision_cfg.model .. "`")
        else
            vim.health.warn("bundled vision extension not found at " .. vision_path, {
                "Reinstall pi2.nvim or unset `vision.model` to disable the vision fallback",
            })
        end

        -- Version floor: the vision extension needs a public
        -- ModelRegistry.getProvider() (pi 0.81.0+). Below that every image
        -- submission fast-fails with a `[pi-vision]` error and the prompt is
        -- restored — no crash, but the feature never works.
        local vision_min = Compat.vision_min_supported
        if not pi_version then
            vim.health.warn(
                "Could not verify pi version against the vision fallback requirement (pi >= " .. vision_min .. ")",
                {
                    "Fix the pi version detection above, or unset `vision.model` to disable the vision fallback",
                }
            )
        else
            local cmp_vision = Compat.compare_versions(pi_version, vision_min)
            if cmp_vision == nil then
                vim.health.warn(
                    "Could not compare pi version `"
                        .. pi_version
                        .. "` against the vision fallback minimum `"
                        .. vision_min
                        .. "`"
                )
            elseif cmp_vision < 0 then
                vim.health.error(
                    "pi version `" .. pi_version .. "` is older than the vision fallback minimum `" .. vision_min .. "`",
                    {
                        "Upgrade pi to " .. vision_min .. "+ or unset `vision.model` to disable the vision fallback",
                        "With an older pi, image submissions fast-fail with a `[pi-vision]` error and the prompt is restored (no crash)",
                    }
                )
            else
                vim.health.ok(
                    "pi version `"
                        .. pi_version
                        .. "` satisfies the vision fallback requirement (pi >= "
                        .. vision_min
                        .. ")"
                )
            end
        end
    end

    -- ── Bundled auto-title extension ──────────────────────────────────
    if Config.options.title == nil or Config.options.title.enabled ~= false then
        local title_path = Cli.title_extension_path()
        if vim.uv.fs_stat(title_path) then
            vim.health.ok("bundled auto-title extension found")
        else
            vim.health.warn("bundled auto-title extension not found at " .. title_path, {
                "Reinstall pi2.nvim or set `title.enabled = false` to disable auto titles",
            })
        end

        -- Version floor: the title extension needs pi.setSessionName() /
        -- pi.getSessionName() and the extension turn_end event. Below the
        -- floor sessions stay unnamed (first-message fallback) — no crash.
        local title_min = Compat.title_min_supported
        if not pi_version then
            vim.health.warn(
                "Could not verify pi version against the auto-title requirement (pi >= " .. title_min .. ")",
                {
                    "Fix the pi version detection above, or set `title.enabled = false` to disable auto titles",
                }
            )
        else
            local cmp_title = Compat.compare_versions(pi_version, title_min)
            if cmp_title == nil then
                vim.health.warn(
                    "Could not compare pi version `"
                        .. pi_version
                        .. "` against the auto-title minimum `"
                        .. title_min
                        .. "`"
                )
            elseif cmp_title < 0 then
                vim.health.error(
                    "pi version `" .. pi_version .. "` is older than the auto-title minimum `" .. title_min .. "`",
                    {
                        "Upgrade pi to " .. title_min .. "+ or set `title.enabled = false` to disable auto titles",
                        "With an older pi, sessions stay unnamed (first-message fallback) — no crash",
                    }
                )
            else
                vim.health.ok(
                    "pi version `" .. pi_version .. "` satisfies the auto-title requirement (pi >= " .. title_min .. ")"
                )
            end
        end
    end

    -- ── Bundled model-scope bridge extension ────────────────────────────
    local scope_path = Cli.scoped_models_extension_path()
    if vim.uv.fs_stat(scope_path) then
        vim.health.ok("bundled model-scope bridge extension found")
    else
        vim.health.warn("bundled model-scope bridge extension not found at " .. scope_path, {
            "Reinstall pi2.nvim",
        })
    end

    -- Version floor: the bridge reads ctx.scopedModels (pi 0.83.0+). Below
    -- the floor it stays silent and :PiSelectModel falls back to
    -- config.models / the full list — degraded scope mirroring, no crash.
    -- Warn (not error): when no --models/enabledModels scoping is configured
    -- on the pi side this layer is inert anyway.
    local scope_min = Compat.scoped_models_min_supported
    if not pi_version then
        vim.health.warn(
            "Could not verify pi version against the model-scope bridge requirement (pi >= " .. scope_min .. ")"
        )
    else
        local cmp_scope = Compat.compare_versions(pi_version, scope_min)
        if cmp_scope == nil then
            vim.health.warn(
                "Could not compare pi version `"
                    .. pi_version
                    .. "` against the model-scope bridge minimum `"
                    .. scope_min
                    .. "`"
            )
        elseif cmp_scope < 0 then
            vim.health.warn(
                "pi version `" .. pi_version .. "` is older than the model-scope bridge minimum `" .. scope_min .. "`",
                {
                    "Upgrade pi to " .. scope_min .. "+ so :PiSelectModel mirrors --models/enabledModels scoping",
                    "With an older pi, :PiSelectModel ignores backend scoping and lists all models instead (no crash)",
                }
            )
        else
            vim.health.ok(
                "pi version `"
                    .. pi_version
                    .. "` satisfies the model-scope bridge requirement (pi >= "
                    .. scope_min
                    .. ")"
            )
        end
    end

    -- ── Bundled background bash tasks extension ───────────────────────
    local bg_path = Cli.bg_tasks_extension_path()
    if vim.uv.fs_stat(bg_path) then
        vim.health.ok("bundled background bash tasks extension found")
    else
        vim.health.warn("bundled background bash tasks extension not found at " .. bg_path, {
            "Reinstall pi2.nvim",
            "Without it `run_in_background` / `&`-prefix are unavailable and :PiTasks stays empty",
        })
    end

    -- Version floor: bg-tasks overrides the built-in bash tool via
    -- pi.registerTool() and re-exports createBashToolDefinition() /
    -- getShellConfig() from the package root, all verified on pi 0.85.1
    -- (exact introduction version unknown — floor set to validated version).
    -- Below the floor the extension fails to load and pi logs the error —
    -- sessions keep stock bash, no crash, :PiTasks stays empty.
    local bg_min = Compat.bg_tasks_min_supported
    if not pi_version then
        vim.health.warn(
            "Could not verify pi version against the background bash tasks requirement (pi >= " .. bg_min .. ")"
        )
    else
        local cmp_bg = Compat.compare_versions(pi_version, bg_min)
        if cmp_bg == nil then
            vim.health.warn(
                "Could not compare pi version `"
                    .. pi_version
                    .. "` against the background bash tasks minimum `"
                    .. bg_min
                    .. "`"
            )
        elseif cmp_bg < 0 then
            vim.health.warn(
                "pi version `" .. pi_version .. "` is older than the background bash tasks minimum `" .. bg_min .. "`",
                {
                    "Upgrade pi to " .. bg_min .. "+ so `run_in_background` and the `&` prefix work",
                    "With an older pi the extension fails to load and bash stays stock — no crash",
                }
            )
        else
            vim.health.ok(
                "pi version `"
                    .. pi_version
                    .. "` satisfies the background bash tasks requirement (pi >= "
                    .. bg_min
                    .. ")"
            )
        end
    end

    -- ── Bundled progress-update extension ──────────────────────────────
    -- Parent sessions only, unconditional, no config. A missing file or an
    -- old pi are the only user-diagnosable failures: L2 reminders would stay
    -- silent and long runs would stay one collapsed group until the final
    -- answer; nothing crashes.
    local progress_path = Cli.progress_updates_extension_path()
    if vim.uv.fs_stat(progress_path) then
        vim.health.ok("bundled progress-update extension found")
    else
        vim.health.warn("bundled progress-update extension not found at " .. progress_path, {
            "Reinstall pi2.nvim",
            "Without it long tool-call runs stay one collapsed group until the final answer",
        })
    end

    local progress_min = Compat.progress_updates_min_supported
    if not pi_version then
        vim.health.warn(
            "Could not verify pi version against the progress-update requirement (pi >= " .. progress_min .. ")"
        )
    else
        local cmp_progress = Compat.compare_versions(pi_version, progress_min)
        if cmp_progress == nil then
            vim.health.warn(
                "Could not compare pi version `"
                    .. pi_version
                    .. "` against the progress-update minimum `"
                    .. progress_min
                    .. "`"
            )
        elseif cmp_progress < 0 then
            vim.health.warn(
                "pi version `" .. pi_version .. "` is older than the progress-update minimum `" .. progress_min .. "`",
                {
                    "Upgrade pi to " .. progress_min .. "+ so transient progress reminders fire",
                    "With an older pi the context_with_system hook never fires (no crash); the static guideline still applies when supported",
                }
            )
        else
            vim.health.ok(
                "pi version `"
                    .. pi_version
                    .. "` satisfies the progress-update requirement (pi >= "
                    .. progress_min
                    .. ")"
            )
        end
    end

    -- ── Bundled compaction extension ───────────────────────────────────
    -- L1 (bounded file lists), L2 (opt-in structured checkpoint summaries),
    -- L3 (post-compaction state snapshot), L4 (opt-in tool-result pruning).
    -- The extension is inert until a compaction event fires, so the only
    -- user-diagnosable failures are a missing file, a too-old pi, and the
    -- pathological `keep >= window - reserve` combination.
    local compaction_cfg = Config.options.compaction or {}
    local compaction_ext_cfg = compaction_cfg.extension or {}
    local compaction_path = Cli.compaction_extension_path()
    if compaction_ext_cfg.enabled == false then
        vim.health.ok("bundled compaction extension disabled (`compaction.extension.enabled = false`)")
    elseif vim.uv.fs_stat(compaction_path) then
        vim.health.ok("bundled compaction extension found (`" .. compaction_path .. "`)")
    else
        vim.health.warn("bundled compaction extension not found at " .. compaction_path, {
            "Reinstall pi2.nvim",
            "Without it compaction keeps pi's stock behaviour and :PiCompactions shows only pi's own numbers",
        })
    end

    local compaction_min = Compat.compaction_min_supported
    if compaction_ext_cfg.enabled == false then
        -- Nothing to verify: the user turned the extension off.
    elseif not pi_version then
        vim.health.warn(
            "Could not verify pi version against the compaction extension requirement (pi >= " .. compaction_min .. ")"
        )
    else
        local cmp_compaction = Compat.compare_versions(pi_version, compaction_min)
        if cmp_compaction == nil then
            vim.health.warn(
                "Could not compare pi version `"
                    .. pi_version
                    .. "` against the compaction extension minimum `"
                    .. compaction_min
                    .. "`"
            )
        elseif cmp_compaction < 0 then
            vim.health.warn(
                "pi version `"
                    .. pi_version
                    .. "` is older than the compaction extension minimum `"
                    .. compaction_min
                    .. "`",
                {
                    "Upgrade pi to " .. compaction_min .. "+ so the cleaner / checkpoint / state layers load",
                    "With an older pi the extension fails to load and compaction stays stock — no crash",
                }
            )
        else
            vim.health.ok(
                "pi version `"
                    .. pi_version
                    .. "` satisfies the compaction extension requirement (pi >= "
                    .. compaction_min
                    .. ")"
            )
        end
    end

    local cleaner_cfg = compaction_ext_cfg.cleaner or {}
    local checkpoint_cfg = compaction_ext_cfg.checkpoint or {}
    local state_cfg = compaction_ext_cfg.state or {}
    local prune_cfg = compaction_ext_cfg.prune or {}
    if compaction_ext_cfg.enabled ~= false then
        vim.health.ok(
            string.format(
                "compaction layers: cleaner %s (read≤%s, modified≤%s) · checkpoint %s · state %s · prune %s",
                cleaner_cfg.enabled == false and "off" or "on",
                tostring(cleaner_cfg.max_read or 50),
                tostring(cleaner_cfg.max_modified or 100),
                checkpoint_cfg.enabled == true and "on" or "off",
                state_cfg.enabled == false and "off" or "on",
                prune_cfg.enabled == true and "on" or "off"
            )
        )
        if checkpoint_cfg.enabled == true and checkpoint_cfg.model == nil then
            vim.health.ok(
                "compaction checkpoint uses the session model (no `compaction.extension.checkpoint.model` pinned)"
            )
        elseif checkpoint_cfg.enabled == true then
            vim.health.ok("compaction checkpoint uses `" .. tostring(checkpoint_cfg.model) .. "`")
        end
    end

    -- pi's own compaction settings, as the statusline countdown resolves them
    -- for a session whose window is not known here (global layer + defaults).
    local compaction_ok, CompactionSettings = pcall(require, "pi.compaction.settings")
    if compaction_ok then
        local effective = CompactionSettings.resolve(nil, nil, nil)
        local source = effective.source == "default" and "defaults" or ("settings.json via " .. effective.source)
        vim.health.ok(
            string.format(
                "pi compaction settings: reserveTokens=%d keepRecentTokens=%d enabled=%s (%s)",
                effective.reserve,
                effective.keep,
                effective.enabled and "true" or "false",
                source
            )
        )
        if effective.invalid then
            vim.health.warn("invalid compaction setting `" .. effective.invalid .. "`; the next layer answers for it", {
                "Fix the value in ~/.pi/agent/settings.json or .pi/settings.json",
                "The statusline shows `· ?` while it stays invalid",
            })
        end
        vim.health.ok("compaction runtime file: `" .. require("pi.compaction.extension").state_path() .. "`")
    end

    -- ── Bundled ask extension ──────────────────────────────────────────
    -- The `ask` tool (bounded multiple-choice questions the model blocks on)
    -- fails in three user-diagnosable ways: the file is missing, the runtime
    -- config was never written (the extension then silently runs on its
    -- defaults), and a pi too old for the blocking host call.
    local ask_cfg = Config.options.ask or {}
    if ask_cfg.enabled ~= false then
        local ask_path = Cli.ask_extension_path()
        if vim.uv.fs_stat(ask_path) then
            vim.health.ok("bundled ask extension found (`" .. ask_path .. "`)")
        else
            vim.health.warn("bundled ask extension not found at " .. ask_path, {
                "Reinstall pi2.nvim or set `ask = { enabled = false }` to disable the ask tool",
            })
        end

        -- Runtime file: the extension re-reads enabled / max_questions /
        -- max_options / allow_free_text / timeout_ms from it on every tool
        -- call. No file means the values never reached a process, so the
        -- extension would answer its own defaults.
        local Ask = require("pi.ask")
        local published = Ask.published()
        if published then
            -- Report the value the extension actually acts on: a `false` here is
            -- a working state (the tool is registered inactive), not a problem.
            vim.health.ok("ask runtime config: " .. (published.enabled and "enabled" or "disabled by config"))
        else
            vim.health.warn("ask runtime config has not been written yet (" .. Ask.state_path() .. ")", {
                "It is written by `config.setup()` and by every RPC spawn; restart Neovim or run `:PiReload`",
                "Without it the ask extension runs on its defaults; set `ask = { enabled = false }` to disable it",
            })
        end

        -- Version floor: the ask tool needs the blocking ctx.ui.select host call
        -- plus the AbortSignal / timeout options (verified on pi 1.6.0). Below
        -- the floor the host answers `unsupported` and the extension falls back
        -- to one plain select per question — degraded, no crash.
        local ask_min = "1.6.0"
        if pi_version then
            local cmp_ask = Compat.compare_versions(pi_version, ask_min)
            if cmp_ask == nil then
                vim.health.warn(
                    "Could not compare pi version `" .. pi_version .. "` against the ask minimum `" .. ask_min .. "`"
                )
            elseif cmp_ask < 0 then
                vim.health.warn("pi version `" .. pi_version .. "` is older than the ask minimum `" .. ask_min .. "`", {
                    "Upgrade pi to " .. ask_min .. "+ so the ask dialog renders natively",
                    "With an older pi each question falls back to a plain select; set `ask = { enabled = false }` to disable the ask tool",
                })
            else
                vim.health.ok(
                    "pi version `" .. pi_version .. "` satisfies the ask requirement (pi >= " .. ask_min .. ")"
                )
            end
        end
    end

    -- ── Bundled goal extension ─────────────────────────────────────────
    local goal_cfg = Config.options.goal or {}
    if goal_cfg.enabled == false then
        vim.health.ok("bundled goal extension disabled (`goal.enabled = false`)")
    else
        local goal_path = Cli.goal_extension_path()
        if vim.uv.fs_stat(goal_path) then
            vim.health.ok("bundled goal extension found (`" .. goal_path .. "`)")
        else
            vim.health.warn("bundled goal extension not found at " .. goal_path, {
                "Reinstall pi2.nvim or set `goal = { enabled = false }` to disable session goals",
                "Without it `/goal` and :PiGoal are unavailable",
            })
        end

        local goal_min = Compat.goal_min_supported
        if not pi_version then
            vim.health.warn("Could not verify pi version against the goal requirement (pi >= " .. goal_min .. ")", {
                "Fix the pi version detection above, or set `goal = { enabled = false }` to disable session goals",
            })
        else
            local cmp_goal = Compat.compare_versions(pi_version, goal_min)
            if cmp_goal == nil then
                vim.health.warn(
                    "Could not compare pi version `" .. pi_version .. "` against the goal minimum `" .. goal_min .. "`"
                )
            elseif cmp_goal < 0 then
                vim.health.warn(
                    "pi version `" .. pi_version .. "` is older than the goal minimum `" .. goal_min .. "`",
                    {
                        "Upgrade pi to " .. goal_min .. "+ so the goal extension loads",
                        "With an older pi the extension fails to load and `/goal` is unavailable — no crash",
                        "Set `goal = { enabled = false }` to silence this check",
                    }
                )
            else
                vim.health.ok(
                    "pi version `" .. pi_version .. "` satisfies the goal requirement (pi >= " .. goal_min .. ")"
                )
            end
        end
    end

    -- ── Three-column layout ───────────────────────────────────────────
    -- The layout resolves itself from config at open time, so the only thing
    -- worth reporting here is a configuration the user cannot see fail:
    -- an invalid takeover mode, a deprecated position, a chat column the
    -- columns squeeze below the usable floor, and legacy rows that a full-tab
    -- layout cannot honor.
    local Workspace = require("pi.ui.workspace")
    local layout_cfg = Config.resolve_side_layout()
    local full_tab = layout_cfg and layout_cfg.full_tab
    if full_tab == nil or full_tab == "never" or full_tab == "auto" or full_tab == "always" then
        vim.health.ok("`layout.side.full_tab` = `" .. tostring(full_tab or "always") .. "`")
    else
        vim.health.warn("Invalid `layout.side.full_tab`: `" .. tostring(full_tab) .. "`", {
            'Use "always" (agent owns the tab; the default), "auto" (take over only an untouched `:tabnew` tab) or "never" (split layout)',
        })
    end
    if layout_cfg and layout_cfg.position == "bottom" then
        vim.health.warn('`layout.side.position = "bottom"` is not supported by the three-column layout', {
            'The chat column opens on the right instead; use "left" or "right"',
        })
    end

    --- Column a panel config selects, or nil for a legacy horizontal row.
    ---@param position any
    ---@return "left"|"right"|nil
    local function column_of(position)
        if position == "left" or position == "right" then
            return position
        end
        return nil
    end

    local sessions_cfg = Config.options.sessions_list or {}
    local tasks_cfg = Config.options.tasks_panel or {}
    local todo_panel_cfg = (Config.options.todo or {}).panel or {}
    local sessions_col = column_of(sessions_cfg.position) or "left"
    local tasks_col = column_of(tasks_cfg.position)
    local todo_col = column_of(todo_panel_cfg.position) or sessions_col
    -- The first panel in stacking order owns the width of its column.
    local left_spec, right_spec
    for _, owner in ipairs({
        { edge = sessions_col, width = sessions_cfg.width },
        { edge = tasks_col, width = tasks_cfg.width },
        { edge = todo_col, width = todo_panel_cfg.width or 40 },
    }) do
        if owner.edge == "left" and not left_spec then
            left_spec = owner.width
        elseif owner.edge == "right" and not right_spec then
            right_spec = owner.width
        end
    end

    local mode = (full_tab == "auto" or full_tab == "always") and "full" or "split"
    local chat_spec = mode == "split" and ((layout_cfg and layout_cfg.width) or 80) or nil
    local columns = Workspace.resolve_columns(left_spec, right_spec, vim.o.columns, mode, chat_spec)
    local chat_width = columns.chat or columns.flex
    if chat_width < columns.min_chat then
        vim.health.warn(
            string.format("Chat column is only %d columns wide at %d editor columns", chat_width, vim.o.columns),
            {
                "Widen the editor or narrow `sessions_list.width` / `tasks_panel.width` / `todo.panel.width`",
            }
        )
    else
        vim.health.ok(string.format("Chat column %d columns wide at %d editor columns", chat_width, vim.o.columns))
    end

    if mode == "full" then
        for _, panel in ipairs({
            { name = "sessions_list", position = sessions_cfg.position },
            { name = "tasks_panel", position = tasks_cfg.position },
            { name = "todo.panel", position = todo_panel_cfg.position },
        }) do
            if panel.position == "top" or panel.position == "bottom" then
                vim.health.warn(
                    string.format(
                        '`%s.position = "%s"` is not part of the full-tab three-column layout',
                        panel.name,
                        panel.position
                    ),
                    { 'That panel opens in the left column instead; use "left" or "right"' }
                )
            end
        end
    end

    -- ── Image compression tools ────────────────────────────────────────
    local compress_cfg = Config.options.prompt and Config.options.prompt.image_compress or {}
    if compress_cfg.enable ~= false then
        local ImageCompress = require("pi.image_compress")
        local configured = compress_cfg.tool or "auto"
        local tool = ImageCompress._detect_tool(configured)
        if tool then
            vim.health.ok("image compression tool found: `" .. tool .. "`")
        elseif configured ~= "auto" then
            vim.health.warn("configured image compression tool `" .. configured .. "` not found in PATH", {
                "Install " .. configured .. ' or set `prompt.image_compress.tool = "auto"`',
            })
        else
            vim.health.info("no image compression tool found (sips/magick/ffmpeg); images will be sent uncompressed")
        end
    end
end

return M
