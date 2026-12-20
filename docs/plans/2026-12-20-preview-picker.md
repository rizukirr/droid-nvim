# Pick a Compose preview from a list: Implementation Plan

**Spec:** docs/specs/2026-12-20-preview-picker-design.md
**Goal:** Make `:DroidPreview` list the module's previews to pick from when the cursor is not in a preview function.
**Architecture:** `lua/droid/preview.lua` gets one function that runs an `android preview` subcommand, used by the existing renderer and by a new picker. The command stays the same.

## Global constraints

- Neovim 0.11 and later, no new dependency.
- `stylua --check .` passes.
- No Co-Authored-By and no generated-by lines in any commit or pull request.

### Task 1: The preview list → verify: `stylua --check . && nvim --headless -u NONE --cmd "set rtp+=." -l tests/android_spec.lua && grep -q "previews from a list" README.md` exits 0

**Blocked by:** none

**Files:**
- Modify: `lua/droid/preview.lua`
- Modify: `lua/droid/commands.lua`
- Modify: `README.md`
- Modify: `tests/android_spec.lua`

- [x] Step 1: Save the patch below to a file outside the repository, exactly as it is, and apply it with `git apply <file>`. Extract it from this file with a command instead of retyping it.

````diff
diff --git a/README.md b/README.md
index b656faa..7132511 100644
--- a/README.md
+++ b/README.md
@@ -455,7 +455,7 @@ These commands require the [`android` CLI](https://developer.android.com/tools/a
 
 | Command | Description |
 | --- | --- |
-| `:DroidPreview` | Render the Compose `@Preview` function under the cursor and open the picture with the OS default viewer. Needs no device and no Android Studio |
+| `:DroidPreview` | Render the Compose `@Preview` function under the cursor and open the picture with the OS default viewer. Anywhere else in a module, pick one of its previews from a list. Needs no device and no Android Studio |
 | `:DroidScreenshot [path]` | Capture device screen; opens the PNG with the OS default viewer |
 | `:DroidScreenshot! [path]` | Capture with `--annotate` (labels UI elements `#1`, `#2`, …) |
 | `:DroidLayout` | Show the UI tree of the screen a device is showing, as JSON: text, resource IDs, content descriptions and bounds. Run it again to refresh |
@@ -467,7 +467,7 @@ These commands require the [`android` CLI](https://developer.android.com/tools/a
 | `:DroidSdk update [package]` | Update one package, or all of them |
 | `:DroidSdk remove [package]` | Remove an SDK package. Without a package, pick one and confirm |
 
-`:DroidPreview` builds the module first, so save the file before you run it. The cursor can be on the function's annotations, its signature or its body. Custom preview annotations such as `@PreviewLightDark` work too, and when a function gives more than one picture, droid asks which to open. A module without a `debug` variant, such as one with product flavors, asks for the variant the first time. Build errors go to the quickfix list. After the first render, the CLI keeps a renderer running in the background so the next ones are fast. It exits after 10 minutes without use, or run `android preview release` to stop it.
+`:DroidPreview` builds the module first, so save the file before you run it. The cursor can be on the function's annotations, its signature or its body. Anywhere else, including files that are not Kotlin, droid lists the previews of the module the file belongs to and renders the one you pick. Custom preview annotations such as `@PreviewLightDark` work too, and when a function gives more than one picture, droid asks which to open. A module without a `debug` variant, such as one with product flavors, asks for the variant the first time. Build errors go to the quickfix list. After the first render, the CLI keeps a renderer running in the background so the next ones are fast. It exits after 10 minutes without use, or run `android preview release` to stop it.
 
 When `android_cli` is active (default `"auto"` + `android` on PATH), the emulator commands (`:DroidEmulator`, `:DroidEmulatorStop`) route through `android emulator …`, and `:DroidRun` uses `android run --apks=…` (install + launch fused into a single call) instead of `gradle install<Variant>` + `am start`.
 
diff --git a/lua/droid/commands.lua b/lua/droid/commands.lua
index c44d757..dea3881 100644
--- a/lua/droid/commands.lua
+++ b/lua/droid/commands.lua
@@ -269,7 +269,7 @@ function M.setup_commands()
 
     vim.api.nvim_create_user_command("DroidPreview", function()
         require("droid.preview").at_cursor()
-    end, { desc = "Render the Compose preview at the cursor and open the picture" })
+    end, { desc = "Render the Compose preview at the cursor, or pick one of the module's, and open the picture" })
 
     -- Android Studio features, through android-cli. Studio must be running
     -- with the project open.
diff --git a/lua/droid/preview.lua b/lua/droid/preview.lua
index 21239b3..5a079f0 100644
--- a/lua/droid/preview.lua
+++ b/lua/droid/preview.lua
@@ -1,5 +1,5 @@
---- Render the Compose preview at the cursor to a picture with android-cli's
---- `android preview render`, which needs neither a device nor Android Studio.
+--- Render a Compose preview to a picture with android-cli's `android preview`,
+--- which needs neither a device nor Android Studio.
 
 local cli = require "droid.backends.android_cli"
 
@@ -184,33 +184,30 @@ function M._function_at(text, row, filename)
     return { name = name, fqn = fqn, annotated = annotated }
 end
 
---- Read what `android preview render --format=json` printed.
----@param stdout string
----@return { images: string[], errors: string[], build_failed: boolean }|nil nil when it is not a render result
-function M._parse_result(stdout)
-    -- The CLI may add a notice about a new version around the JSON.
-    local ok, decoded = pcall(vim.json.decode, stdout:match "{.*}" or "", { luanil = { object = true, array = true } })
-    if not ok or type(decoded) ~= "table" or type(decoded.results) ~= "table" then
-        return nil
-    end
-    local result = { images = {}, errors = {}, build_failed = decoded.globalError ~= nil }
-    for _, item in ipairs(decoded.results) do
+--- Split a render's results into the pictures worth opening and the errors.
+---@param results table[]
+---@return { images: string[], errors: string[], not_preview: boolean }
+local function read_results(results)
+    local read = { images = {}, errors = {}, not_preview = false }
+    for _, item in ipairs(results) do
         local failed = false
         for _, issue in ipairs(item.issues or {}) do
             if issue.severity == "ERROR" then
                 failed = true
+                read.not_preview = read.not_preview
+                    or vim.startswith(issue.message or "", "No @Preview annotations found")
                 -- An exception and the line that threw it say more than its message.
                 local trace = vim.split(issue.stackTrace or "", "\n")
                 local thrown = trace[1] ~= "" and vim.trim(trace[1] .. " " .. vim.trim(trace[2] or ""))
-                table.insert(result.errors, thrown or issue.message or "unknown error")
+                table.insert(read.errors, thrown or issue.message or "unknown error")
             end
         end
         -- A preview that crashed may still come with a picture, a blank one.
         if item.imagePath and not failed then
-            table.insert(result.images, item.imagePath)
+            table.insert(read.images, item.imagePath)
         end
     end
-    return result
+    return read
 end
 
 --- What a picture shows, from its file name: the function, the preview's own
@@ -241,17 +238,16 @@ end
 
 ---@class droid.PreviewTarget
 ---@field file string the source file
----@field name string
----@field fqn string
+---@field name string what messages call it: the function, or the module when listing
+---@field fqn string|nil the function's compiled name, nil when listing
 ---@field module string directory of the module's build script
 
-local render
-
---- Report a build that failed before rendering. A missing `debug` variant asks
---- which one to use and renders again.
+--- Report a build that failed. A missing `debug` variant asks which one to use
+--- and tries again.
 ---@param target droid.PreviewTarget
 ---@param result vim.SystemCompleted
-local function build_failed(target, result)
+---@param again fun(target: droid.PreviewTarget)
+local function build_failed(target, result, again)
     local stderr = result.stderr or ""
     local available = stderr:match "Available variants: ([^\r\n]+)"
     if available then
@@ -262,7 +258,7 @@ local function build_failed(target, result)
         local function use(variant)
             if variant then
                 variants[target.module] = variant
-                render(target)
+                again(target)
             end
         end
         if #choices == 1 then
@@ -290,22 +286,22 @@ local function build_failed(target, result)
     vim.notify(("Preview of %s: the build failed%s"):format(target.name, hint), vim.log.levels.ERROR)
 end
 
---- Build the module and render `target`. A render still going is stopped, so
---- the newest one wins.
+--- Build the module and run an `android preview` subcommand on it. One still
+--- going is stopped, so the newest one wins.
 ---@param target droid.PreviewTarget
-function render(target)
-    local args = { "preview", "render", "--daemon", "--format=json", "--fqn=" .. target.fqn }
-    -- A new folder each time, which Neovim deletes when it exits.
-    table.insert(args, "--output=" .. vim.fn.tempname())
+---@param args string[]
+---@param again fun(target: droid.PreviewTarget) starts over once a variant is picked
+---@param done fun(output: table) gets the decoded JSON of a build that worked
+local function run(target, args, again, done)
+    local argv = vim.list_extend({ "preview" }, args)
     if variants[target.module] then
-        table.insert(args, "@" .. variants[target.module])
+        table.insert(argv, "@" .. variants[target.module])
     end
     if running then
         running:kill "sigterm"
     end
-    vim.notify(("Rendering %s..."):format(target.name), vim.log.levels.INFO)
     local process
-    process = vim.system(cli.argv(args), {
+    process = vim.system(cli.argv(argv), {
         text = true,
         cwd = target.module,
         env = require("droid.gradle").sdk_env(),
@@ -315,8 +311,10 @@ function render(target)
                 return
             end
             running = nil
-            local parsed = M._parse_result(result.stdout or "")
-            if not parsed then
+            -- The CLI may add a notice about a new version around the JSON.
+            local json = (result.stdout or ""):match "{.*}" or ""
+            local ok, output = pcall(vim.json.decode, json, { luanil = { object = true, array = true } })
+            if not ok or type(output) ~= "table" or not (output.results or output.previews) then
                 local message = vim.trim(result.stderr or "")
                 vim.notify(
                     ("Preview failed: %s. `android update` gets the latest android-cli"):format(
@@ -324,30 +322,84 @@ function render(target)
                     ),
                     vim.log.levels.ERROR
                 )
-                return
-            end
-            if parsed.build_failed then
+            elseif output.globalError then
                 -- A failed build leaves nothing to show.
-                build_failed(target, result)
-                return
-            end
-            if #parsed.errors > 0 then
-                vim.notify(
-                    ("Preview of %s failed: %s"):format(target.name, table.concat(parsed.errors, "\n")),
-                    vim.log.levels.ERROR
-                )
-            end
-            if #parsed.images > 0 then
-                open(parsed.images)
-            elseif #parsed.errors == 0 then
-                vim.notify(("Preview of %s gave no picture"):format(target.name), vim.log.levels.ERROR)
+                build_failed(target, result, again)
+            else
+                done(output)
             end
         end)
     end)
     running = process
 end
 
---- Render the @Preview function at the cursor and open its picture.
+local pick
+
+---@param target droid.PreviewTarget
+local function render(target)
+    vim.notify(("Rendering %s..."):format(target.name), vim.log.levels.INFO)
+    -- A new folder each time, which Neovim deletes when it exits.
+    local folder = "--output=" .. vim.fn.tempname()
+    local args = { "render", "--daemon", "--format=json", "--fqn=" .. target.fqn, folder }
+    run(target, args, render, function(output)
+        local read = read_results(output.results or {})
+        if read.not_preview then
+            -- Annotated with something else, such as @OptIn.
+            pick(target.file, target.module)
+            return
+        end
+        if #read.errors > 0 then
+            vim.notify(
+                ("Preview of %s failed: %s"):format(target.name, table.concat(read.errors, "\n")),
+                vim.log.levels.ERROR
+            )
+        end
+        if #read.images > 0 then
+            open(read.images)
+        elseif #read.errors == 0 then
+            vim.notify(("Preview of %s gave no picture"):format(target.name), vim.log.levels.ERROR)
+        end
+    end)
+end
+
+--- Ask which of the module's previews to render.
+---@param file string
+---@param module string
+function pick(file, module)
+    local name = vim.fs.basename(module)
+    vim.notify(("Looking for previews in %s..."):format(name), vim.log.levels.INFO)
+    local function list(target)
+        run(target, { "list", "--format=json" }, list, function(output)
+            -- A function is listed once per picture it gives.
+            local fqns, seen = {}, {}
+            for _, preview in ipairs(output.previews or {}) do
+                local fqn = preview.methodFqn
+                if fqn and not seen[fqn] then
+                    seen[fqn] = true
+                    table.insert(fqns, fqn)
+                end
+            end
+            if #fqns == 0 then
+                vim.notify(("No @Preview functions in %s"):format(name), vim.log.levels.WARN)
+                return
+            end
+            vim.ui.select(fqns, {
+                prompt = "Select preview to render:",
+                format_item = function(fqn)
+                    return (fqn:gsub("^(.*)%.(.-)$", "%2 (%1)"))
+                end,
+            }, function(fqn)
+                if fqn then
+                    render { file = file, name = fqn:match "[^.]+$", fqn = fqn, module = module }
+                end
+            end)
+        end)
+    end
+    list { file = file, name = name, module = module }
+end
+
+--- Render the @Preview function at the cursor and open its picture. Anywhere
+--- else in a module, ask which of its previews to render.
 function M.at_cursor()
     if not cli.is_available() then
         vim.notify(
@@ -357,26 +409,29 @@ function M.at_cursor()
         return
     end
     local file = vim.fs.normalize(vim.api.nvim_buf_get_name(0))
-    if vim.bo.buftype ~= "" or not file:match "%.kt$" then
-        vim.notify("Previews live in Kotlin files. This buffer is not one", vim.log.levels.WARN)
+    if vim.bo.buftype ~= "" or file == "" then
+        vim.notify("Open a file of the module to preview first", vim.log.levels.WARN)
         return
     end
     if vim.bo.modified or not vim.uv.fs_stat(file) then
         vim.notify("Save the file first: the preview is built from disk", vim.log.levels.WARN)
         return
     end
-    local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
-    local found = M._function_at(text, vim.api.nvim_win_get_cursor(0)[1], file)
-    if not found or not found.annotated then
-        vim.notify("No @Preview function at the cursor", vim.log.levels.WARN)
-        return
-    end
-    local script = vim.fs.root(file, { "build.gradle.kts", "build.gradle" })
-    if not script then
+    local module = vim.fs.root(file, { "build.gradle.kts", "build.gradle" })
+    if not module then
         vim.notify("No build.gradle(.kts) found above this file", vim.log.levels.ERROR)
         return
     end
-    render { file = file, name = found.name, fqn = found.fqn, module = script }
+    local found
+    if file:match "%.kt$" then
+        local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
+        found = M._function_at(text, vim.api.nvim_win_get_cursor(0)[1], file)
+    end
+    if found and found.annotated then
+        render { file = file, name = found.name, fqn = found.fqn, module = module }
+    else
+        pick(file, module)
+    end
 end
 
 return M
diff --git a/tests/android_spec.lua b/tests/android_spec.lua
index 17a551a..55caf5b 100644
--- a/tests/android_spec.lua
+++ b/tests/android_spec.lua
@@ -686,7 +686,8 @@ check("the function at the cursor is found with the class it compiles into", fun
 end)
 
 -- A fake `android` logs its arguments and folder, and answers with
--- FAKE_PREVIEW_OUT on stdout and FAKE_PREVIEW_ERR on stderr.
+-- FAKE_PREVIEW_OUT on stdout, or FAKE_PREVIEW_LIST for `preview list`, and
+-- FAKE_PREVIEW_ERR on stderr.
 local preview_project = vim.fs.joinpath(root, "preview")
 local preview_file = vim.fs.joinpath(preview_project, "app/src/main/kotlin/Home.kt")
 write(vim.fs.joinpath(preview_project, "settings.gradle.kts"), { "" })
@@ -699,14 +700,15 @@ write(fake_android, {
     'echo "$PWD $*" >> "' .. preview_log .. '"',
     'printf "%s" "$FAKE_PREVIEW_ERR" >&2',
     'case "$*" in',
+    '"preview list"*) if [ -n "$FAKE_PREVIEW_LIST" ]; then printf "%s" "$FAKE_PREVIEW_LIST"; exit 0; fi ;;',
     '*@demoDebug) printf "%s" "$FAKE_PREVIEW_OK"; exit 0 ;;',
     "esac",
     'printf "%s" "$FAKE_PREVIEW_OUT"; exit "${FAKE_PREVIEW_EXIT:-0}"',
 }, true)
 
 -- Runs :DroidPreview on the fixture and waits for `count` notifications or
--- opened pictures after the "Rendering" one.
-local function run_preview(env, count)
+-- opened pictures after the first one, which says what it is doing.
+local function run_preview(env, count, row, file)
     local cli = require "droid.backends.android_cli"
     local argv, available, ui_open = cli.argv, cli.is_available, vim.ui.open
     cli.argv = function(args)
@@ -719,13 +721,13 @@ local function run_preview(env, count)
     vim.ui.open = function(path)
         table.insert(opened, path)
     end
-    for _, key in ipairs { "OUT", "ERR", "OK", "EXIT" } do
+    for _, key in ipairs { "OUT", "LIST", "ERR", "OK", "EXIT" } do
         vim.env["FAKE_PREVIEW_" .. key] = env[key]
     end
     notes, selects = {}, {}
     vim.fn.delete(preview_log)
-    vim.cmd.edit(preview_file)
-    vim.api.nvim_win_set_cursor(0, { 5, 0 })
+    vim.cmd.edit(file or preview_file)
+    vim.api.nvim_win_set_cursor(0, { row or 5, 0 })
     vim.cmd "DroidPreview"
     vim.wait(5000, function()
         return #opened + #notes - 1 >= count
@@ -779,6 +781,40 @@ check(":DroidPreview says why there is no picture", function()
     assert(notified "not a valid command" and notified "android update", vim.inspect(notes))
 end)
 
+check(":DroidPreview lists the module's previews when the cursor is not in one", function()
+    local listed = vim.json.encode {
+        success = true,
+        previews = {
+            { methodFqn = "com.x.HomeKt.HomePreview", name = "Big" },
+            { methodFqn = "com.x.HomeKt.HomePreview", name = "Light" },
+            { methodFqn = "com.x.Outer$Inner.Deep" },
+        },
+    }
+    local env = { LIST = "A new version is available\n" .. listed, OUT = rendered "/out/Deep_0.png" }
+    answers["Select preview to render:"] = "com.x.Outer$Inner.Deep"
+    local script = vim.fs.joinpath(preview_project, "app/build.gradle.kts")
+    for _, file in ipairs { preview_file, script } do
+        local opened, calls = run_preview(env, 2, 1, file)
+        assert(vim.deep_equal(opened, { "/out/Deep_0.png" }), vim.inspect { opened, notes })
+        assert(vim.deep_equal(selects[1].items, { "com.x.HomeKt.HomePreview", "com.x.Outer$Inner.Deep" }))
+        assert(#calls == 2 and calls[1]:find("/app preview list ", 1, true), vim.inspect(calls))
+        assert(calls[2]:find("--fqn=com.x.Outer$Inner.Deep ", 1, true), calls[2])
+    end
+
+    -- An annotated function that turns out not to be a preview.
+    local issue = { severity = "ERROR", message = "No @Preview annotations found on method 'com.x.HomeKt.HomePreview'" }
+    answers["Select preview to render:"] = nil
+    env.OUT = vim.json.encode { success = false, results = { { issues = { issue } } } }
+    run_preview(env, 1)
+    vim.wait(5000, function()
+        return #selects > 0
+    end)
+    assert(#selects == 1 and #vim.fn.readfile(preview_log) == 2 and not notified "failed", vim.inspect(notes))
+
+    local _, empty = run_preview({ LIST = vim.json.encode { success = true, previews = {} } }, 1, 1)
+    assert(#empty == 1 and #selects == 0 and notified "No @Preview functions in app", vim.inspect(notes))
+end)
+
 check(":DroidPreview asks for a variant when there is no debug one, then remembers it", function()
     local env = {
         OUT = vim.json.encode { success = false, globalError = "exit code 1", results = {} },
@@ -794,7 +830,7 @@ check(":DroidPreview asks for a variant when there is no debug one, then remembe
     assert(#opened == 1 and #calls == 1 and #selects == 0, vim.inspect { calls, selects })
 end)
 
-check(":DroidPreview does not build without a saved preview at the cursor", function()
+check(":DroidPreview does not build without a saved file in a module", function()
     local cli = require "droid.backends.android_cli"
     local available = cli.is_available
     cli.is_available = function()
@@ -802,14 +838,17 @@ check(":DroidPreview does not build without a saved preview at the cursor", func
     end
     vim.fn.delete(preview_log)
     vim.cmd.edit(preview_file)
-    vim.api.nvim_win_set_cursor(0, { 1, 0 })
     notes = {}
-    vim.cmd "DroidPreview"
-    assert(notified "No @Preview function at the cursor", vim.inspect(notes))
     vim.api.nvim_buf_set_lines(0, -1, -1, false, { "// edit" })
     vim.cmd "DroidPreview"
     assert(notified "Save the file first", vim.inspect(notes))
     vim.cmd "edit!"
+    vim.cmd "enew"
+    vim.cmd "DroidPreview"
+    assert(notified "Open a file of the module", vim.inspect(notes))
+    vim.cmd.edit(vim.fs.joinpath(preview_project, "settings.gradle.kts"))
+    vim.cmd "DroidPreview"
+    assert(notified "No build.gradle(.kts) found", vim.inspect(notes))
     cli.is_available = available
     vim.cmd "DroidPreview"
     assert(notified "DroidPreview requires android-cli", vim.inspect(notes))
````

- [x] Step 2: Run `stylua --check .`
- [x] Step 3: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/android_spec.lua`
- [x] Step 4: Commit those four files with the message `List the module's previews when :DroidPreview is not in one`
