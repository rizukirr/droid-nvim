# droid.nvim

Build, run, test and debug Android apps from Neovim, with Kotlin and Groovy language servers and Compose previews.

## Requirements

- Neovim 0.11+ (0.13+ to show Compose previews inside Neovim)
- Android SDK, and `gradlew` in the project root
- Java 11+, only for the Groovy language server
- Optional: [scrcpy](https://github.com/Genymobile/scrcpy) for `:DroidMirror`
- Optional: the [`android` CLI](https://developer.android.com/tools/agents/android-cli), for previews, screenshots, the layout tree, docs, new projects and SDK packages. droid uses it when it is on PATH
- Optional: curl, for `:DroidVersions`

Run `:checkhealth droid` when something does not work. It checks the project, the SDK, android-cli, devices and the language servers, with advice for each problem.

## SDK setup

Without Android Studio, set these in your shell profile:

```sh
export ANDROID_HOME="$HOME/Android/Sdk"
export ANDROID_AVD_HOME="$HOME/.config/.android/avd"
export PATH="$ANDROID_HOME/emulator:$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
```

On Windows:

```powershell
setx ANDROID_HOME "%LOCALAPPDATA%\Android\Sdk"
setx ANDROID_AVD_HOME "%USERPROFILE%\.android\avd"
setx PATH "%ANDROID_HOME%\emulator;%ANDROID_HOME%\platform-tools;%ANDROID_HOME%\cmdline-tools\latest\bin;%PATH%"
```

droid looks for the SDK in `android.android_home`, then `vim.g.android_sdk`, then `$ANDROID_SDK_ROOT` or `$ANDROID_HOME`, then the usual install folders. It passes the same SDK to android-cli, and to Gradle when `ANDROID_HOME` is unset.

## Installation

```lua
-- lazy.nvim
{
  "rizukirr/droid-nvim",
  ft = { "kotlin", "groovy", "xml" },
  opts = {},
}
```

droid has no dependencies. These help:

- [mason.nvim](https://github.com/mason-org/mason.nvim) lets droid offer to install the Kotlin and Groovy servers. Without it, put them on PATH or set `$KOTLIN_LSP_DIR`.
- [nvim-treesitter](https://github.com/nvim-treesitter/nvim-treesitter) with `:TSInstall kotlin groovy` gives richer highlighting and better `:DroidKdoc` parsing.
- Any `vim.ui.select` picker gives floating device, variant and preview pickers: [telescope-ui-select](https://github.com/nvim-telescope/telescope-ui-select.nvim), [snacks.picker](https://github.com/folke/snacks.nvim), [fzf-lua](https://github.com/ibhagwan/fzf-lua) (`register_ui_select()`) or [mini.pick](https://github.com/echasnovski/mini.pick) (`MiniPick.ui_select`).

> [!Important]
> droid starts the Kotlin and Groovy language servers itself. Turn off other plugins that configure them, such as nvim-lspconfig, to avoid two clients.

## Configuration

Every option is optional. The defaults:

```lua
require("droid").setup({
    lsp = {
        enabled = true,                    -- all language servers
        jre_path = nil,                    -- Java for the servers (auto-detected)
        folding = true,                    -- fold by the server's foldingRange
        kotlin = {
            enabled = true,
            jdk_for_symbol_resolution = nil,
            jvm_args = {},                 -- server JVM options, e.g. { "-Xmx4g" }
            root_markers = nil,
            import_progress = "progress",  -- or "off"
            shared_server = true,          -- one server per project for all Neovims (kotlin-lsp 271+)
            auto_reload = true,            -- reload the workspace when a build file is saved
            suppress_diagnostics = {},     -- e.g. { "PackageDirectoryMismatch" }
            suppress_when_annotated = { FunctionName = { "Composable" } },
            completion_case_sensitivity = nil, -- "none", "firstLetter" or "all"
            code_lens = true,              -- Run/Debug lenses above main and tests, `grx` runs one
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
        groovy = {
            enabled = true,
            root_markers = nil,            -- default: build.gradle, settings.gradle
        },
    },
    logcat = {
        mode = "horizontal",               -- "horizontal", "vertical" or "float"
        height = 15,
        width = 80,
        float_width = 120,
        float_height = 30,
        max_lines = 5000,                  -- 0 keeps all
        filters = {
            package = "mine",              -- "mine" (auto-detect), a package, or "none"
            log_level = "v",               -- v, d, i, w, e, f
            tag = nil,
            grep_pattern = nil,
        },
    },
    android = {
        android_home = nil,
        android_avd_home = nil,
        auto_select_single_target = true,  -- use the only running device without asking
        logcat_startup_delay_ms = 2000,
    },
    android_cli = "auto",                  -- true requires it, false never uses it
    preview = {
        in_editor = true,                  -- draw previews inside Neovim when the terminal can
        layout = "split",                  -- "split" on the right, or "float"
    },
    editor = {
        indent = true,                     -- restore Neovim's Kotlin indenter
        file_templates = true,             -- offer scaffolds for a new empty .kt file
        templates = {},                    -- extra templates: { ["Name"] = "body" }
    },
})
```

`vim.b.droid_lsp_disabled = true` turns the servers off for one buffer. A `.droid-lsp.lua` in the project root overrides Kotlin settings for that project. droid asks before running it, as Neovim does for 'exrc':

```lua
return { jre_path = "/usr/lib/jvm/java-21", jdk_for_symbol_resolution = "/usr/lib/jvm/java-21" }
```

## Compose previews

`:DroidPreview` renders the `@Preview` function under the cursor with android-cli. No device and no Android Studio are needed. Save the file first, since the module is built from disk.

On Neovim 0.13+ in a terminal with the kitty graphics protocol (kitty, Ghostty, WezTerm and others), a window opens on the right with a spinner, then shows the picture. Each save in the module renders it again, and the old picture stays until the new one is ready. A failed build shows the reason in the window and the errors in the quickfix list. `q` or `:DroidPreviewHide` closes the window, and `:DroidPreviewShow` brings it back as it was, without rendering. While it is hidden, saving does not render either. `layout = "float"` uses a popup instead, and other terminals or `in_editor = false` open the system image viewer.

Away from a preview function, `:DroidPreview` renders the last preview of the project, so it works from any file. `:DroidPreviewList` picks from the module's previews. Custom annotations such as `@PreviewLightDark` work, and a module without a `debug` variant asks for one. The CLI keeps a renderer running for 10 minutes after the last render, `android preview release` stops it.

A function with several `@Preview`s gets a tab for each. `:DroidPreviewNext` and `:DroidPreviewPrev` switch between them from the code, `<Tab>` and `<S-Tab>` in the preview window, or click a tab. Saving stays on the same tab. A tab is called after the preview's `name`. Without one it is "Default", its arguments such as "Night", or "Variant 1" when several previews have no name.

The picture is drawn behind text, so messages and popups over it stay visible. A colorscheme that sets a background makes the picture cover the background of popups, though not their text. Neovim's image support is experimental.

## Language servers

| Language | Server | Java |
| --- | --- | --- |
| Kotlin | kotlin-lsp | bundled with the server |
| Groovy | groovy-language-server | 11+ |

A server starts with the first file of its type. droid looks in `$KOTLIN_LSP_DIR` or `$GROOVY_LSP_DIR`, then Mason, then PATH, and offers to install it with Mason when it finds none. Java comes from `lsp.jre_path`, then `$JAVA_HOME`, then `java` on PATH.

With kotlin-lsp 271+, every Neovim on a project shares one server through its `lsp-router`, so the project is imported and held in memory once. The server exits 10 seconds after the last Neovim leaves. `:DroidLspStop` ends only this Neovim's session, while `:DroidLspRestart` and `:DroidCleanWorkspace` restart the server and the other Neovims reconnect. `shared_server = false` gives each Neovim its own.

Saving a build file reloads the project model, as Android Studio's Gradle sync does. `:DroidLspRefresh` does it by hand, and `:DroidLspLog` shows the sync log. Import progress goes to LSP progress, so fidget.nvim, lualine or `vim.lsp.status()` show it.

Code actions follow the project's `.idea/inspectionProfiles`. A refactoring with problems lists them in the quickfix list and asks before continuing, a fix with variants asks which, and a fix that ends in a rename starts one. Go to definition on a library class opens it decompiled, with the server attached.

`:DroidRenameFile` renames the file and its class and fixes every import. File managers do the same when they send LSP file operations: oil.nvim does (set `lsp_file_methods = { autosave_changes = "unmodified" }` to save the edited files), and nvim-lsp-file-operations adds it to nvim-tree and neo-tree.

### Troubleshooting kotlin-lsp

- Out of memory on a large project: `lsp.kotlin.jvm_args = { "-Xmx4g" }`.
- droid says the build has expired: run `:MasonUpdate`, `:MasonInstall kotlin-lsp` and `:DroidLspRestart`. When Mason lags behind the [releases](https://github.com/Kotlin/kotlin-lsp/releases), name one: `:MasonInstall kotlin-lsp@kotlin-lsp/v271.4960.0`.
- Unresolved imports although Gradle builds: `:DroidExportWorkspace` writes the imported project model to `workspace.json` to show what the server sees.
- Reloading needs kotlin-lsp 263.4702.0 or later. droid falls back to a restart on older builds.

## Tests and debugging

Run Test and Debug Test lenses sit above each test class and method, and `grx` runs the one on the line. `:DroidTest` runs the test around the cursor, `:DroidTest debug` debugs it, and `:DroidTestLast` runs the last one again. droid runs the module's Gradle test task, so failures go to the quickfix list on the failing line. This covers local tests in `src/test`, not device tests, and needs Gradle 7.6+.

Debugging needs [nvim-dap](https://github.com/mfussenegger/nvim-dap):

```lua
local dap, droid_dap = require("dap"), require("droid.lsp.dap")
for type, adapter in pairs(droid_dap.adapters()) do
    dap.adapters[type] = adapter
end
dap.configurations.kotlin = droid_dap.default_configs()
```

`intellij_jvm` runs the main class on a JVM, and `intellij_gradle` runs it through Gradle. A configuration needs only `mainClass`, best with `file`, and can set `args`, `vmArgs`, `cwd`, `env`, `envFile`, `stepFilters` and, for Gradle, `gradleArgs`. `:DroidThreadDump` shows the threads of the session.

## Kotlin editing

droid restores Neovim's own Kotlin indenter when another plugin replaced it. The width comes from `shiftwidth`, so pin 4 with an `.editorconfig` (`[*.{kt,kts}]` with `indent_size = 4`). A new empty `.kt` file offers Class, Interface, Data class, Object, Enum and Sealed class scaffolds. `:DroidKdoc` writes a KDoc stub for the function under the cursor.

## Commands

### Build and run

| Command | Description |
| --- | --- |
| `:DroidRun` | Pick a variant and a running device, then build, install, launch and open logcat |
| `:DroidBuild` | Build the APK of a variant |
| `:DroidClean` | Clean the project |
| `:DroidSync` | Sync dependencies |
| `:DroidTask <task>` | Run any Gradle task |
| `:DroidGradleStop` | Stop the running task |
| `:DroidGradleModule` | Open the module's `build.gradle(.kts)` |
| `:DroidGradleProject` | Open the root `build.gradle(.kts)` |
| `:DroidGradleSettings` | Open `settings.gradle(.kts)` |
| `:DroidGradleVersion` | Open `gradle/libs.versions.toml` |

Gradle runs in the droid panel, which opens again when a task fails. Errors from Kotlin, Java, resources, the manifest and build scripts go to the quickfix list on their line. The `:DroidGradle*` jumps take modifiers, such as `:vert DroidGradleModule`.

### Devices

| Command | Description |
| --- | --- |
| `:DroidEmulator` | Start an emulator, or create or delete one |
| `:DroidEmulator cold` | Start with a full boot, skipping the saved snapshot |
| `:DroidEmulatorStop` | Stop the emulator |
| `:DroidMirror` | Mirror the device screen with scrcpy |
| `:DroidClearData` | Clear the app's data |
| `:DroidForceStop` | Force stop the app |
| `:DroidUninstall` | Uninstall the app |

droid warns when an emulator has not booted after 3 minutes. A broken snapshot can cause that, and `:DroidEmulator cold` gets past it with apps and data kept.

### Images

| Command | Description |
| --- | --- |
| `:DroidImagePicker` | Pick one or more images in the system file dialog and add them to a module's `res/drawable` |

A project with several modules asks which one gets the image, listing those that `settings.gradle(.kts)` includes. The folder is created when missing, the file name becomes a valid resource name such as `my_icon`, and a taken name asks for another one. With several images picked, each question is asked once for all of them. Dismissing a name prompt skips only that image.

For an SVG, droid offers to convert it to a vector drawable. It runs the converter behind Android Studio's Vector Asset tool, from the SDK's `cmdline-tools`, so Studio is not needed but a JDK is. An SVG kept as it is goes to `res/raw`, because Gradle rejects it in `res/drawable`.

For a PNG or JPEG, droid asks whether to put it in `res/drawable` as it is or to create density images. These need a JDK. The original goes to `drawable-xxxhdpi`, and smaller versions go to `-xxhdpi`, `-xhdpi`, `-hdpi` and `-mdpi`, so export it at 4x: a 192 px icon shows at 48 dp. WebP, AVIF, GIF, BMP and nine-patch files are saved as they are.

The dialog needs `zenity` or `kdialog` on Linux. Without one, droid asks for the path.

### Logcat

| Command | Description |
| --- | --- |
| `:DroidLogcat` | Open logcat |
| `:DroidLogcatFilter log_level=d tag=MyTag` | Filter by `log_level`, `tag`, `package` or `grep`, combined freely |
| `:DroidLogcatClear` | Clear the buffer and keep streaming |
| `:DroidLogcatStop` | Stop logcat |
| `:DroidStackTrace` | Put the stack trace under the cursor, or the last one, in the quickfix list |

`gf` on a stack frame in logcat or build output opens its source. The panel follows new lines while the cursor is on the last one. Filtered by package, logcat follows the app to its new process after a crash.

### android-cli

| Command | Description |
| --- | --- |
| `:DroidPreview` | Render the Compose preview at the cursor, or the last one, see [Compose previews](#compose-previews) |
| `:DroidPreviewList` | Pick one of the module's previews to render |
| `:DroidPreviewHide`, `:DroidPreviewShow` | Hide the preview, or show it again without rendering |
| `:DroidPreviewToggle` | Hide the preview when it is open, show it when it is hidden |
| `:DroidPreviewNext`, `:DroidPreviewPrev` | Switch between the pictures of a function with several `@Preview`s |
| `:DroidScreenshot [path]` | Capture the device screen and open it. `!` labels the UI elements |
| `:DroidLayout` | Show the UI tree of the device screen as JSON. `!` includes hidden elements |
| `:DroidDocs <query>` | Search the Android Knowledge Base and open a result |
| `:DroidCreate` | Create a new project from a template |
| `:DroidSdk [install\|update\|remove] [package]` | List, install, update or remove SDK packages |

With android-cli, the emulator commands and `:DroidRun` go through it as well, except emulators on Windows.

### Project-wide

None of these need Android Studio.

| Command | Description |
| --- | --- |
| `:DroidLint` | Check all Kotlin code of the project with kotlin-lsp, into the quickfix list |
| `:DroidLint android` | Run Android Lint on the current file's module through Gradle, into the quickfix list |
| `:DroidDeclaration [symbol]` | Jump to the declaration of a symbol, or of a resource such as `R.string.title` or `@string/title` |
| `:DroidUsages [symbol]` | List the usages of a symbol or a resource across modules at the cursor |
| `:DroidVersions [ids...]` | Latest versions, e.g. `androidx.compose.ui:ui agp kotlin`, or the dependency on the line |

Usages, and several declarations, show in a small list at the cursor. Enter or a click jumps to the item, `<C-q>` moves the list to quickfix, and `q` or `<Esc>` closes it. With a single result droid jumps right away.

kotlin-lsp has to finish importing the project first, which can take minutes the first time. `:DroidLint` needs kotlin-lsp 271.4960.0 or newer.

### Language servers

| Command | Description |
| --- | --- |
| `:DroidImports` | Add missing imports and organize them. A name with several candidates is left to its quick fix |
| `:DroidFormat` | Format the buffer or the selection |
| `:DroidSymbols` | Document symbols in the location list |
| `:DroidWorkspaceSymbols` | Workspace symbols in the location list |
| `:DroidReferences` | References in the quickfix list |
| `:DroidGoToTest` | Jump between a class and its tests |
| `:DroidHover` | Signature and documentation of the symbol, also for Compose functions such as `Button`, where the server's own hover is empty |
| `:DroidGoToSuper` | Jump to the declaration this one overrides |
| `:DroidCallHierarchy [incoming\|outgoing]` | Calls to or from the symbol |
| `:DroidTypeHierarchy [subtypes\|supertypes]` | Implementations or base types |
| `:DroidRename` | Rename the symbol |
| `:DroidRenameFile [path]` | Rename the file, its class and its imports |
| `:DroidCodeAction` | Code actions |
| `:DroidQuickFix` | Quick fix for the current line |
| `:DroidInlayHintsToggle` | Toggle inlay hints in the buffer |
| `:DroidHintsToggle` | Toggle hint diagnostics |
| `:DroidTest [debug]`, `:DroidTestLast` | Run or debug tests |
| `:DroidThreadDump` | Threads of the debug session |
| `:DroidKdoc` | KDoc stub for the function |
| `:DroidLspRefresh` | Reload the project model |
| `:DroidLspLog` | Open the project sync log |
| `:DroidExportWorkspace` | Write the imported project model to `workspace.json` |
| `:DroidLspClearCache` | Delete this project's index and reindex |
| `:DroidCleanWorkspace` | Stop all servers and clear their caches and indexes |
| `:DroidLspStop` | Stop this Neovim's clients |
| `:DroidLspRestart` | Restart all servers |

## Keybindings

droid sets none. For example:

```lua
vim.keymap.set("n", "<leader>ar", ":DroidRun<CR>")
vim.keymap.set("n", "<leader>ab", ":DroidBuild<CR>")
vim.keymap.set("n", "<leader>ae", ":DroidEmulator<CR>")
vim.keymap.set("n", "<leader>al", ":DroidLogcat<CR>")
vim.keymap.set("n", "<leader>ap", ":DroidPreview<CR>")
vim.keymap.set("n", "<leader>aP", ":DroidPreviewList<CR>")
vim.keymap.set("n", "<leader>an", ":DroidPreviewNext<CR>")
vim.keymap.set("n", "<leader>aN", ":DroidPreviewPrev<CR>")
vim.keymap.set("n", "<leader>ao", ":DroidImports<CR>")
vim.keymap.set("n", "<leader>gt", ":DroidGoToTest<CR>")
vim.api.nvim_create_autocmd("LspAttach", {
    callback = function(ev)
        if vim.bo[ev.buf].filetype == "kotlin" then
            vim.keymap.set("n", "K", "<cmd>DroidHover<CR>", { buffer = ev.buf })
        end
    end,
})
```

## Known limitations

JetBrains marks kotlin-lsp and its Android Gradle Plugin support as experimental. With 271.4960.0 an Android app imports and navigates: hover, completion, diagnostics, inlay hints, definitions and references across files, symbols and imports work. Compose and Kotlin Multiplatform are not supported yet. Servers before 271.3588.0 call every `@Composable` function badly named, which `suppress_when_annotated` hides.

When the server falls short, `:DroidBuild` catches compile errors. kotlin-lsp does not resolve Android resources, so `:DroidDeclaration` and `:DroidUsages` find those by name in the project's files.

## License

MIT
