local M = {}

local defaults = {
    logcat = {
        mode = "horizontal", -- "horizontal" | "vertical" | "float"
        height = 15,
        width = 80,
        float_width = 120,
        float_height = 30,
        max_lines = 5000, -- ring-buffer cap; 0 disables trimming
        filters = {
            package = "mine", -- "mine" (auto-detect), specific package, or "none"
            log_level = "v", -- v, d, i, w, e, f
            tag = nil,
            grep_pattern = nil,
        },
    },
    lsp = {
        enabled = true, -- Master toggle for all LSPs
        jre_path = nil, -- Shared JRE path (auto-detected from bundled/JAVA_HOME/system)
        folding = true, -- Fold by the server's foldingRange instead of indentation

        -- Kotlin LSP (kotlin-lsp / kotlin-language-server)
        kotlin = {
            enabled = true,
            jdk_for_symbol_resolution = nil, -- JDK path for kotlin-lsp symbol resolution
            jvm_args = {}, -- Extra JVM options for the server, e.g. { "-Xmx4g" }, passed through IJ_JAVA_OPTIONS
            import_progress = "progress", -- "progress" reports the import as LSP progress (fidget, lualine, vim.lsp.status); "off" is silent
            root_markers = nil, -- Override root detection
            suppress_diagnostics = {}, -- Diagnostic codes to hide, e.g. { "PackageDirectoryMismatch" }
            -- Codes to hide only on declarations carrying one of the annotations.
            -- kotlin-lsp before 271.3588.0 reports every @Composable function as
            -- badly named. 271.3588.0 fixed it, and the rule stays for older servers.
            suppress_when_annotated = { FunctionName = { "Composable" } },
            -- Case matching of completion: "none", "firstLetter" or "all". nil keeps
            -- the server default, "firstLetter". Applies after :DroidLspRestart.
            completion_case_sensitivity = nil,
            code_lens = true, -- Show Run/Debug lenses above main functions and tests; main and debugging need nvim-dap
            -- Share one kotlin-lsp between Neovim instances on the same project
            -- through the lsp-router that ships with kotlin-lsp 271+. The server
            -- outlives Neovim and exits 10s after its last client leaves.
            shared_server = true,
            auto_reload = true, -- Reload the LSP workspace when a build file (build.gradle, pom.xml, …) is saved
            inlay_hints = {
                enabled = true,
                parameters = true,
                parameters_compiled = true,
                parameters_excluded = false,
                types_property = true,
                types_variable = true,
                function_return = true,
                function_parameter = true,
                lambda_return = true,
                lambda_receivers_parameters = true,
                value_ranges = true,
                kotlin_time = true,
                call_chains = false,
            },
        },

        -- Groovy LSP (groovy-language-server)
        groovy = {
            enabled = true,
            root_markers = nil, -- Override root detection (defaults: build.gradle, settings.gradle)
        },
    },
    android = {
        auto_select_single_target = true,
        android_home = nil,
        android_avd_home = nil,
        logcat_startup_delay_ms = 2000,
    },
    -- android-cli backend. "auto" uses the `android` binary if it's on
    -- PATH; true forces it on (errors when unavailable); false disables
    -- it entirely. When active, droid-nvim routes emulator management,
    -- :DroidRun deploy, screenshots, and KB docs through android-cli.
    android_cli = "auto",
    preview = {
        -- Show :DroidPreview pictures in a floating window when the terminal can
        -- draw images (Neovim 0.13+ and the kitty graphics protocol). false
        -- always opens them in the system image viewer.
        in_editor = true,
        -- "split" shows them in a window on the right that renders again on
        -- each save of a file in the module. "float" shows them in a popup.
        layout = "split",
    },
    -- Editor-experience features for Kotlin buffers. Independent of `lsp`.
    editor = {
        indent = true, -- restore Neovim's built-in GetKotlinIndent() when a plugin (e.g. treesitter indent) has overridden it
        file_templates = true, -- offer templates when creating a new .kt file
        templates = {}, -- user template map merged over defaults: { ["Name"] = "body" }
    },
}

M.config = vim.deepcopy(defaults)

local function validate_config(cfg)
    local valid_modes = { horizontal = true, vertical = true, float = true }
    if cfg.logcat and cfg.logcat.mode and not valid_modes[cfg.logcat.mode] then
        vim.notify("Invalid logcat mode. Using 'horizontal'", vim.log.levels.WARN)
        cfg.logcat.mode = "horizontal"
    end

    if cfg.logcat then
        if cfg.logcat.height and (type(cfg.logcat.height) ~= "number" or cfg.logcat.height <= 0) then
            cfg.logcat.height = 15
        end
        if cfg.logcat.width and (type(cfg.logcat.width) ~= "number" or cfg.logcat.width <= 0) then
            cfg.logcat.width = 80
        end
        if cfg.logcat.max_lines ~= nil and (type(cfg.logcat.max_lines) ~= "number" or cfg.logcat.max_lines < 0) then
            cfg.logcat.max_lines = 5000
        end
    end
end

function M.setup(opts)
    opts = opts or {}
    validate_config(opts)
    M.config = vim.tbl_deep_extend("force", M.config, opts)
    -- Deep-extend merges maps, so the default Composable rule would survive a
    -- user's `{}`. The user's map replaces it instead.
    local kotlin = opts.lsp and opts.lsp.kotlin
    if kotlin and kotlin.suppress_when_annotated then
        M.config.lsp.kotlin.suppress_when_annotated = kotlin.suppress_when_annotated
    end
end

function M.get()
    return M.config
end

return M
