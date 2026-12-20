# Render a Compose preview from Neovim: Implementation Plan

**Spec:** docs/specs/2026-12-20-droid-preview-design.md
**Goal:** Add `:DroidPreview`, which renders the Compose preview function under the cursor with android-cli and opens the picture.
**Architecture:** A new module, `lua/droid/preview.lua`, finds the function in the buffer's text, runs the CLI in the module's folder and reads its JSON. `lua/droid/commands.lua` registers the command. Build errors go through the existing `lua/droid/build_errors.lua`.

## Global constraints

- Neovim 0.11 and later, no new dependency.
- `stylua --check .` passes.
- No Co-Authored-By and no generated-by lines in any commit or pull request.

### Task 1: The :DroidPreview command → verify: `stylua --check . && nvim --headless -u NONE --cmd "set rtp+=." -l tests/android_spec.lua && grep -q DroidPreview README.md && grep -q DroidPreview lua/droid/health.lua` exits 0

**Blocked by:** none

**Files:**
- Create: `lua/droid/preview.lua`
- Modify: `lua/droid/commands.lua`
- Modify: `lua/droid/health.lua`
- Modify: `README.md`
- Modify: `tests/android_spec.lua`

- [ ] Step 1: Save the patch below to a file outside the repository, exactly as it is, and apply it with `git apply <file>`. Extract it from this file with a command instead of retyping it.

````diff
diff --color -ruN base/lua/droid/commands.lua repo/lua/droid/commands.lua
--- a/lua/droid/commands.lua
+++ b/lua/droid/commands.lua
@@ -267,6 +267,10 @@
         end)
     end, { nargs = "?", complete = "file", bang = true })
 
+    vim.api.nvim_create_user_command("DroidPreview", function()
+        require("droid.preview").at_cursor()
+    end, { desc = "Render the Compose preview at the cursor and open the picture" })
+
     -- Android Studio features, through android-cli. Studio must be running
     -- with the project open.
     local studio = require "droid.studio"
diff --color -ruN base/lua/droid/health.lua repo/lua/droid/health.lua
--- a/lua/droid/health.lua
+++ b/lua/droid/health.lua
@@ -112,7 +112,7 @@
         h.warn(
             "`android` binary not found on PATH",
             "Install android-cli from https://developer.android.com/tools/agents. "
-                .. "Until then droid uses adb, emulator and avdmanager, and :DroidScreenshot and :DroidDocs are unavailable"
+                .. "Until then droid uses adb, emulator and avdmanager, and :DroidPreview, :DroidScreenshot and :DroidDocs are unavailable"
         )
         return
     end
@@ -148,7 +148,7 @@
         h.info(("%-10s -> %s"):format(cap, note))
     end
 
-    h.info "CLI-only commands available: :DroidScreenshot, :DroidLayout, :DroidDocs, :DroidCreate, :DroidSdk"
+    h.info "CLI-only commands available: :DroidPreview, :DroidScreenshot, :DroidLayout, :DroidDocs, :DroidCreate, :DroidSdk"
 
     -- :DroidLint, :DroidDeclaration, :DroidUsages, :DroidVersions and
     -- :DroidStudioOpen need Studio running with the project open.
diff --color -ruN base/lua/droid/preview.lua repo/lua/droid/preview.lua
--- /dev/null
+++ b/lua/droid/preview.lua
@@ -0,0 +1,332 @@
+--- Render the Compose preview at the cursor to a picture with android-cli's
+--- `android preview render`, which needs neither a device nor Android Studio.
+
+local cli = require "droid.backends.android_cli"
+
+local M = {}
+
+-- The variant picked per module, for modules without a plain `debug` one.
+---@type table<string, string>
+local variants = {}
+
+---@type vim.SystemObj|nil
+local running = nil
+
+--- Blank out comments and literals, so the braces and words left are code.
+--- Columns may shift, lines do not.
+---@param text string
+---@return string[]
+local function code_lines(text)
+    local out, pos = {}, 1
+    local function skip_to(stop)
+        out[#out + 1] = text:sub(pos, stop):gsub("[^\n]", " ")
+        pos = stop + 1
+    end
+    while pos <= #text do
+        local two, three = text:sub(pos, pos + 1), text:sub(pos, pos + 2)
+        local char = two:sub(1, 1)
+        if two == "//" then
+            skip_to((text:find("\n", pos, true) or #text + 1) - 1)
+        elseif two == "/*" then
+            -- Kotlin's block comments nest.
+            local depth, at = 1, pos + 2
+            while depth > 0 and at <= #text do
+                local mark = text:sub(at, at + 1)
+                depth = depth + (mark == "/*" and 1 or mark == "*/" and -1 or 0)
+                at = at + ((mark == "/*" or mark == "*/") and 2 or 1)
+            end
+            skip_to(at - 1)
+        elseif three == '"""' then
+            local _, stop = text:find('""""*', pos + 3)
+            skip_to(stop or #text)
+        elseif char == '"' or char == "'" then
+            local at = pos + 1
+            while at <= #text and not text:sub(at, at):match("[\n" .. char .. "]") do
+                at = at + (text:sub(at, at) == "\\" and 2 or 1)
+            end
+            skip_to(text:sub(at, at) == "\n" and at - 1 or math.min(at, #text))
+        else
+            local stop = (text:find("[/\"']", pos + 1) or #text + 1) - 1
+            out[#out + 1] = text:sub(pos, stop)
+            pos = stop + 1
+        end
+    end
+    return vim.split(table.concat(out), "\n", { plain = true })
+end
+
+--- The last line of the declaration that starts on line `first`.
+---@param lines string[] from code_lines
+---@param first integer
+---@return integer
+local function last_line(lines, first)
+    local depth = 0
+    for i = first, #lines do
+        for bracket in lines[i]:gmatch "[%(%){}]" do
+            depth = depth + ((bracket == "(" or bracket == "{") and 1 or -1)
+        end
+        local following = lines[i + 1] or ""
+        -- A declaration goes on after `=`, or when the next line continues it.
+        if depth <= 0 and not lines[i]:match "=%s*$" and not following:match "^%s*[{=:.]" then
+            return i
+        end
+    end
+    return #lines
+end
+
+--- The function whose annotations, signature or body cover a line.
+---@param text string Kotlin source
+---@param row integer 1-based
+---@param filename string names the class of top-level functions
+---@return { name: string, fqn: string, annotated: boolean }|nil `annotated` when
+---it carries an annotation besides @Composable, so it may be a preview
+function M._function_at(text, row, filename)
+    local lines = code_lines(text)
+    local name, at, first
+    for i, line in ipairs(lines) do
+        name = line:match "%f[%w]fun%s+`?([^`(]-)`?%s*%("
+        if name then
+            first = i
+            -- Annotations sit right above, with no blank line or other code between.
+            while first > 1 and lines[first - 1]:find "%S" and not lines[first - 1]:find "[{}]" do
+                if lines[first - 1]:find "%f[%w]fun%f[%W]" then
+                    break
+                end
+                first = first - 1
+            end
+            if first <= row and row <= last_line(lines, i) then
+                at = i
+                break
+            end
+        end
+    end
+    if not at then
+        return nil
+    end
+
+    local annotated = false
+    for i = first, at do
+        for annotation in lines[i]:gmatch "@([%w_.]+)" do
+            annotated = annotated or not annotation:match "%f[%w]Composable$"
+        end
+    end
+
+    -- vibekit: a class opening on the function's own line is not seen. Scan
+    -- by position instead of by line if unformatted sources matter.
+    local package, classes = nil, {}
+    for i = 1, at - 1 do
+        package = package or lines[i]:match "^%s*package%s+([%w_.`]+)"
+        local class = lines[i]:match "%f[%w]class%s+([%w_]+)"
+            or lines[i]:match "%f[%w]interface%s+([%w_]+)"
+            or lines[i]:match "%f[%w]object%s+([%w_]+)"
+            or lines[i]:match "%f[%w]companion%s+object%f[%W]" and "Companion"
+        if class and last_line(lines, i) >= at then
+            classes[#classes + 1] = class
+        end
+    end
+    if #classes == 0 then
+        local stem = vim.fs.basename(filename):gsub("%.kt$", ""):gsub("[^%w_]", "_")
+        classes[1] = text:match '@file:%s*JvmName%(%s*"([^"]+)"' or (stem:sub(1, 1):upper() .. stem:sub(2) .. "Kt")
+    end
+    local fqn = table.concat(classes, "$") .. "." .. name
+    if package then
+        fqn = package:gsub("`", "") .. "." .. fqn
+    end
+    return { name = name, fqn = fqn, annotated = annotated }
+end
+
+--- Read what `android preview render --format=json` printed.
+---@param stdout string
+---@return { images: string[], errors: string[], build_failed: boolean }|nil nil when it is not a render result
+function M._parse_result(stdout)
+    -- The CLI may add a notice about a new version around the JSON.
+    local ok, decoded = pcall(vim.json.decode, stdout:match "{.*}" or "", { luanil = { object = true, array = true } })
+    if not ok or type(decoded) ~= "table" or type(decoded.results) ~= "table" then
+        return nil
+    end
+    local result = { images = {}, errors = {}, build_failed = decoded.globalError ~= nil }
+    for _, item in ipairs(decoded.results) do
+        local failed = false
+        for _, issue in ipairs(item.issues or {}) do
+            if issue.severity == "ERROR" then
+                failed = true
+                -- An exception and the line that threw it say more than its message.
+                local trace = vim.split(issue.stackTrace or "", "\n")
+                local thrown = trace[1] ~= "" and vim.trim(trace[1] .. " " .. vim.trim(trace[2] or ""))
+                table.insert(result.errors, thrown or issue.message or "unknown error")
+            end
+        end
+        -- A preview that crashed may still come with a picture, a blank one.
+        if item.imagePath and not failed then
+            table.insert(result.images, item.imagePath)
+        end
+    end
+    return result
+end
+
+--- What a picture shows, from its file name: the function, the preview's own
+--- name and its number, without the hash in between.
+---@param path string
+---@return string
+local function label(path)
+    return (vim.fs.basename(path):gsub("%.png$", ""):gsub("_%x%x%x%x%x%x%x%x(_%d+)$", "%1"))
+end
+
+---@param images string[]
+local function open(images)
+    local function view(path)
+        if not path then
+            return
+        end
+        local _, err = vim.ui.open(path)
+        if err then
+            vim.notify(("Preview saved to %s, but it did not open: %s"):format(path, err), vim.log.levels.WARN)
+        end
+    end
+    if #images == 1 then
+        view(images[1])
+        return
+    end
+    vim.ui.select(images, { prompt = "Select preview to open:", format_item = label }, view)
+end
+
+---@class droid.PreviewTarget
+---@field file string the source file
+---@field name string
+---@field fqn string
+---@field module string directory of the module's build script
+
+local render
+
+--- Report a build that failed before rendering. A missing `debug` variant asks
+--- which one to use and renders again.
+---@param target droid.PreviewTarget
+---@param result vim.SystemCompleted
+local function build_failed(target, result)
+    local stderr = result.stderr or ""
+    local available = stderr:match "Available variants: ([^\r\n]+)"
+    if available then
+        -- Release variants cannot render: they have no preview tooling.
+        local choices = vim.tbl_filter(function(variant)
+            return not variant:match "[rR]elease$"
+        end, vim.split(vim.trim(available), ",%s*"))
+        local function use(variant)
+            if variant then
+                variants[target.module] = variant
+                render(target)
+            end
+        end
+        if #choices == 1 then
+            use(choices[1])
+        elseif #choices > 1 then
+            vim.ui.select(choices, { prompt = "Select variant to preview:" }, use)
+        end
+        if #choices > 0 then
+            return
+        end
+    end
+
+    -- stderr holds only the first errors. The log it names has them all.
+    local log = stderr:match "Build log: ([^\r\n]+)"
+    local output = log and vim.uv.fs_stat(log) and table.concat(vim.fn.readfile(log), "\n") or stderr
+    local root = vim.fs.root(target.file, { "settings.gradle.kts", "settings.gradle" }) or target.module
+    local hint = require("droid.build_errors").report(output, result.code, root)
+    if hint == "" then
+        local cause
+        for line in stderr:gmatch "[^\r\n]+" do
+            cause = line:match "^%s*> (.+)$" or cause
+        end
+        hint = (cause and ": " .. cause or "") .. (log and ". Full log: " .. log or "")
+    end
+    vim.notify(("Preview of %s: the build failed%s"):format(target.name, hint), vim.log.levels.ERROR)
+end
+
+--- Build the module and render `target`. A render still going is stopped, so
+--- the newest one wins.
+---@param target droid.PreviewTarget
+function render(target)
+    local args = { "preview", "render", "--daemon", "--format=json", "--fqn=" .. target.fqn }
+    -- A new folder each time, which Neovim deletes when it exits.
+    table.insert(args, "--output=" .. vim.fn.tempname())
+    if variants[target.module] then
+        table.insert(args, "@" .. variants[target.module])
+    end
+    if running then
+        running:kill "sigterm"
+    end
+    vim.notify(("Rendering %s..."):format(target.name), vim.log.levels.INFO)
+    local process
+    process = vim.system(cli.argv(args), {
+        text = true,
+        cwd = target.module,
+        env = require("droid.gradle").sdk_env(),
+    }, function(result)
+        vim.schedule(function()
+            if running ~= process then
+                return
+            end
+            running = nil
+            local parsed = M._parse_result(result.stdout or "")
+            if not parsed then
+                local message = vim.trim(result.stderr or "")
+                vim.notify(
+                    ("Preview failed: %s. `android update` gets the latest android-cli"):format(
+                        message ~= "" and message or "exit " .. result.code
+                    ),
+                    vim.log.levels.ERROR
+                )
+                return
+            end
+            if parsed.build_failed then
+                -- A failed build leaves nothing to show.
+                build_failed(target, result)
+                return
+            end
+            if #parsed.errors > 0 then
+                vim.notify(
+                    ("Preview of %s failed: %s"):format(target.name, table.concat(parsed.errors, "\n")),
+                    vim.log.levels.ERROR
+                )
+            end
+            if #parsed.images > 0 then
+                open(parsed.images)
+            elseif #parsed.errors == 0 then
+                vim.notify(("Preview of %s gave no picture"):format(target.name), vim.log.levels.ERROR)
+            end
+        end)
+    end)
+    running = process
+end
+
+--- Render the @Preview function at the cursor and open its picture.
+function M.at_cursor()
+    if not cli.is_available() then
+        vim.notify(
+            "DroidPreview requires android-cli (`android` not on PATH). See :checkhealth droid.",
+            vim.log.levels.ERROR
+        )
+        return
+    end
+    local file = vim.fs.normalize(vim.api.nvim_buf_get_name(0))
+    if vim.bo.buftype ~= "" or not file:match "%.kt$" then
+        vim.notify("Previews live in Kotlin files. This buffer is not one", vim.log.levels.WARN)
+        return
+    end
+    if vim.bo.modified or not vim.uv.fs_stat(file) then
+        vim.notify("Save the file first: the preview is built from disk", vim.log.levels.WARN)
+        return
+    end
+    local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
+    local found = M._function_at(text, vim.api.nvim_win_get_cursor(0)[1], file)
+    if not found or not found.annotated then
+        vim.notify("No @Preview function at the cursor", vim.log.levels.WARN)
+        return
+    end
+    local script = vim.fs.root(file, { "build.gradle.kts", "build.gradle" })
+    if not script then
+        vim.notify("No build.gradle(.kts) found above this file", vim.log.levels.ERROR)
+        return
+    end
+    render { file = file, name = found.name, fqn = found.fqn, module = script }
+end
+
+return M
diff --color -ruN base/README.md repo/README.md
--- a/README.md
+++ b/README.md
@@ -9,7 +9,7 @@
 - `gradlew` in project root
 - Java 11+ (only for the Groovy language server. kotlin-lsp ships its own)
 - [scrcpy](https://github.com/Genymobile/scrcpy) (optional, for device mirroring)
-- [`android` CLI](https://developer.android.com/tools/agents/android-cli) (optional, used by default when installed; adds `:DroidScreenshot`, `:DroidLayout`, `:DroidDocs`, `:DroidCreate` and `:DroidSdk`, and handles emulators and install-and-launch)
+- [`android` CLI](https://developer.android.com/tools/agents/android-cli) (optional, used by default when installed; adds `:DroidPreview`, `:DroidScreenshot`, `:DroidLayout`, `:DroidDocs`, `:DroidCreate` and `:DroidSdk`, and handles emulators and install-and-launch)
 - Android Studio Quail 2+ (optional, running with the project open; adds `:DroidLint`, `:DroidDeclaration`, `:DroidUsages` and `:DroidVersions`)
 
 ## SDK Environment Setup
@@ -455,6 +455,7 @@
 
 | Command | Description |
 | --- | --- |
+| `:DroidPreview` | Render the Compose `@Preview` function under the cursor and open the picture with the OS default viewer. Needs no device and no Android Studio |
 | `:DroidScreenshot [path]` | Capture device screen; opens the PNG with the OS default viewer |
 | `:DroidScreenshot! [path]` | Capture with `--annotate` (labels UI elements `#1`, `#2`, …) |
 | `:DroidLayout` | Show the UI tree of the screen a device is showing, as JSON: text, resource IDs, content descriptions and bounds. Run it again to refresh |
@@ -466,6 +467,8 @@
 | `:DroidSdk update [package]` | Update one package, or all of them |
 | `:DroidSdk remove [package]` | Remove an SDK package. Without a package, pick one and confirm |
 
+`:DroidPreview` builds the module first, so save the file before you run it. The cursor can be on the function's annotations, its signature or its body. Custom preview annotations such as `@PreviewLightDark` work too, and when a function gives more than one picture, droid asks which to open. A module without a `debug` variant, such as one with product flavors, asks for the variant the first time. Build errors go to the quickfix list. After the first render, the CLI keeps a renderer running in the background so the next ones are fast. It exits after 10 minutes without use, or run `android preview release` to stop it.
+
 When `android_cli` is active (default `"auto"` + `android` on PATH), the emulator commands (`:DroidEmulator`, `:DroidEmulatorStop`) route through `android emulator …`, and `:DroidRun` uses `android run --apks=…` (install + launch fused into a single call) instead of `gradle install<Variant>` + `am start`.
 
 > **Note:** `android emulator` is not supported on Windows; the emulator commands fall back to `avdmanager`/`emulator` there even when `android_cli` is active.
diff --color -ruN base/tests/android_spec.lua repo/tests/android_spec.lua
--- a/tests/android_spec.lua
+++ b/tests/android_spec.lua
@@ -617,3 +617,182 @@
     vim.cmd "silent colder"
     assert(vim.fn.getqflist()[1].text == "keep")
 end)
+
+check("the function at the cursor is found with the class it compiles into", function()
+    local preview = require "droid.preview"
+    local source = {
+        "package com.x.ui", -- 1
+        "",
+        "@Composable",
+        "fun Plain() {",
+        '    Text("} fun no() {") // }', -- 5
+        "}",
+        "",
+        "/** A { brace. */",
+        "@Preview(",
+        '    name = "Dark",', -- 10
+        ")",
+        "@Composable",
+        "private fun HomePreview() {",
+        "    Home(",
+        "        onClick = {},", -- 15
+        "    )",
+        "}",
+        "",
+        "@PreviewLightDark @Composable fun Short() =",
+        "    Home()", -- 20
+        "",
+        "class Outer {",
+        "    object Inner {",
+        "        @Preview",
+        "        @Composable", -- 25
+        '        fun Deep() { Text("""a "quoted" }""") }',
+        "    }",
+        "}",
+    }
+    local function at(row, name)
+        local found = preview._function_at(table.concat(source, "\n"), row, name or "/p/home-screen.kt")
+        return found and (found.fqn .. (found.annotated and " preview" or "")) or "none"
+    end
+    local home = "com.x.ui.Home_screenKt.HomePreview preview"
+    assert(at(1) == "none" and at(7) == "none" and at(22) == "none" and at(28) == "none", at(1) .. at(7) .. at(22))
+    assert(at(5) == "com.x.ui.Home_screenKt.Plain", at(5))
+    for _, row in ipairs { 9, 10, 13, 15, 17 } do
+        assert(at(row) == home, row .. " " .. at(row))
+    end
+    assert(at(20) == "com.x.ui.Home_screenKt.Short preview", at(20))
+    assert(at(25) == "com.x.ui.Outer$Inner.Deep preview", at(25))
+    table.insert(source, 1, '@file:JvmName("Screens")')
+    assert(at(14) == "com.x.ui.Screens.HomePreview preview", at(14))
+end)
+
+-- A fake `android` logs its arguments and folder, and answers with
+-- FAKE_PREVIEW_OUT on stdout and FAKE_PREVIEW_ERR on stderr.
+local preview_project = vim.fs.joinpath(root, "preview")
+local preview_file = vim.fs.joinpath(preview_project, "app/src/main/kotlin/Home.kt")
+write(vim.fs.joinpath(preview_project, "settings.gradle.kts"), { "" })
+write(vim.fs.joinpath(preview_project, "app/build.gradle.kts"), { "" })
+write(preview_file, { "package com.x", "", "@Preview", "@Composable", "fun HomePreview() {", "}" })
+local preview_log = vim.fs.joinpath(root, "preview.log")
+local fake_android = vim.fs.joinpath(root, "preview-bin", "android")
+write(fake_android, {
+    "#!/bin/sh",
+    'echo "$PWD $*" >> "' .. preview_log .. '"',
+    'printf "%s" "$FAKE_PREVIEW_ERR" >&2',
+    'case "$*" in',
+    '*@demoDebug) printf "%s" "$FAKE_PREVIEW_OK"; exit 0 ;;',
+    "esac",
+    'printf "%s" "$FAKE_PREVIEW_OUT"; exit "${FAKE_PREVIEW_EXIT:-0}"',
+}, true)
+
+-- Runs :DroidPreview on the fixture and waits for `count` notifications or
+-- opened pictures after the "Rendering" one.
+local function run_preview(env, count)
+    local cli = require "droid.backends.android_cli"
+    local argv, available, ui_open = cli.argv, cli.is_available, vim.ui.open
+    cli.argv = function(args)
+        return vim.list_extend({ fake_android }, args)
+    end
+    cli.is_available = function()
+        return true
+    end
+    local opened = {}
+    vim.ui.open = function(path)
+        table.insert(opened, path)
+    end
+    for _, key in ipairs { "OUT", "ERR", "OK", "EXIT" } do
+        vim.env["FAKE_PREVIEW_" .. key] = env[key]
+    end
+    notes, selects = {}, {}
+    vim.fn.delete(preview_log)
+    vim.cmd.edit(preview_file)
+    vim.api.nvim_win_set_cursor(0, { 5, 0 })
+    vim.cmd "DroidPreview"
+    vim.wait(5000, function()
+        return #opened + #notes - 1 >= count
+    end)
+    cli.argv, cli.is_available, vim.ui.open = argv, available, ui_open
+    return opened, vim.uv.fs_stat(preview_log) and vim.fn.readfile(preview_log) or {}
+end
+
+local function rendered(...)
+    local results = vim.tbl_map(function(path)
+        return { imagePath = path }
+    end, { ... })
+    return vim.json.encode { success = true, results = results }
+end
+
+check(":DroidPreview renders the function at the cursor in its module and opens the picture", function()
+    local opened, calls = run_preview({ OUT = "A new version is available\n" .. rendered "/out/HomePreview_0.png" }, 1)
+    assert(vim.deep_equal(opened, { "/out/HomePreview_0.png" }), vim.inspect { opened, notes })
+    assert(#calls == 1 and vim.startswith(calls[1], vim.uv.fs_realpath(preview_project) .. "/app "), vim.inspect(calls))
+    assert(calls[1]:find("preview render ", 1, true), calls[1])
+    assert(calls[1]:find("--fqn=com.x.HomeKt.HomePreview ", 1, true), calls[1])
+
+    answers["Select preview to open:"] = "/out/HomePreview_Big_f428f5e1_0.png"
+    opened = run_preview({ OUT = rendered("/out/HomePreview_Light_0.png", "/out/HomePreview_Big_f428f5e1_0.png") }, 1)
+    assert(vim.deep_equal(opened, { "/out/HomePreview_Big_f428f5e1_0.png" }), vim.inspect { opened, notes })
+end)
+
+check(":DroidPreview says why there is no picture", function()
+    local issue = {
+        severity = "ERROR",
+        message = "boom",
+        stackTrace = "java.lang.Error: boom\n\tat com.x.HomeKt.A(Home.kt:5)\n",
+    }
+    -- The daemon adds a blank picture to a crash.
+    local crash = { success = false, results = { { imagePath = "/out/HomePreview_0.png", issues = { issue } } } }
+    local opened = run_preview({ OUT = vim.json.encode(crash), EXIT = "1" }, 1)
+    assert(#opened == 0 and notified "java.lang.Error: boom at com.x.HomeKt.A(Home.kt:5)", vim.inspect(notes))
+
+    -- stderr is cut short, so the errors come from the log it names.
+    local log = vim.fs.joinpath(root, "build.log")
+    local uri = vim.uri_from_fname(preview_file)
+    write(log, { "e: " .. uri .. ":5:1 first", "e: " .. uri .. ":6:1 second" })
+    local failed = vim.json.encode { success = false, globalError = "exit code 1", results = {} }
+    run_preview({ OUT = failed, ERR = "Build log: " .. log .. "\ne: " .. uri .. ":5:1 first", EXIT = "1" }, 1)
+    assert(notified "2 build errors" and #vim.fn.getqflist() == 2, vim.inspect(notes))
+
+    run_preview({ OUT = failed, ERR = "* What went wrong:\n> No space left", EXIT = "1" }, 1)
+    assert(notified "the build failed: No space left", vim.inspect(notes))
+
+    run_preview({ ERR = "'preview' is not a valid command", EXIT = "2" }, 1)
+    assert(notified "not a valid command" and notified "android update", vim.inspect(notes))
+end)
+
+check(":DroidPreview asks for a variant when there is no debug one, then remembers it", function()
+    local env = {
+        OUT = vim.json.encode { success = false, globalError = "exit code 1", results = {} },
+        ERR = "> Variant 'debug' does not exist. Available variants: demoDebug, demoRelease, prodDebug, prodRelease",
+        OK = rendered "/out/HomePreview_0.png",
+        EXIT = "1",
+    }
+    answers["Select variant to preview:"] = "demoDebug"
+    local opened, calls = run_preview(env, 2)
+    assert(#opened == 1 and #calls == 2 and vim.endswith(calls[2], " @demoDebug"), vim.inspect { calls, notes })
+    assert(vim.deep_equal(selects[1].items, { "demoDebug", "prodDebug" }), vim.inspect(selects))
+    opened, calls = run_preview(env, 1)
+    assert(#opened == 1 and #calls == 1 and #selects == 0, vim.inspect { calls, selects })
+end)
+
+check(":DroidPreview does not build without a saved preview at the cursor", function()
+    local cli = require "droid.backends.android_cli"
+    local available = cli.is_available
+    cli.is_available = function()
+        return true
+    end
+    vim.fn.delete(preview_log)
+    vim.cmd.edit(preview_file)
+    vim.api.nvim_win_set_cursor(0, { 1, 0 })
+    notes = {}
+    vim.cmd "DroidPreview"
+    assert(notified "No @Preview function at the cursor", vim.inspect(notes))
+    vim.api.nvim_buf_set_lines(0, -1, -1, false, { "// edit" })
+    vim.cmd "DroidPreview"
+    assert(notified "Save the file first", vim.inspect(notes))
+    vim.cmd "edit!"
+    cli.is_available = available
+    vim.cmd "DroidPreview"
+    assert(notified "DroidPreview requires android-cli", vim.inspect(notes))
+    assert(not vim.uv.fs_stat(preview_log), "android-cli ran")
+end)
````

- [ ] Step 2: Run `stylua --check .`
- [ ] Step 3: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/android_spec.lua`
- [ ] Step 4: Commit those five files with the message `Render the Compose preview under the cursor with :DroidPreview`
