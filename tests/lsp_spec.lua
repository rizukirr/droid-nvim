-- Headless checks for droid's LSP and Kotlin editor helpers. Run from the repo root:
--   nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua

vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.notify = function() end

local function check(name, fn)
    fn()
    io.stdout:write("ok  " .. name .. "\n")
end

local config = require "droid.config"

check("suppress_when_annotated = {} drops the default rule", function()
    config.setup { lsp = { kotlin = { suppress_when_annotated = {} } } }
    assert(vim.tbl_isempty(config.get().lsp.kotlin.suppress_when_annotated))
    config.setup { lsp = { kotlin = { suppress_when_annotated = { FunctionName = { "Composable" } } } } }
end)

local kdoc = require "droid.kotlin.kdoc"

check("KDoc parses receivers, type parameters and function types", function()
    local cases = {
        { "fun plain(a: Int, b: String): Int", "plain", { "a", "b" }, true },
        { "fun String.ext(x: Int)", "ext", { "x" }, false },
        { "fun <T> List<T>.gen(item: T): List<T>", "gen", { "item" }, true },
        { "fun cb(f: (Int, String) -> Unit, n: Map<String, Int>)", "cb", { "f", "n" }, false },
        { "fun `quoted name`(x: Int)", nil },
    }
    for _, c in ipairs(cases) do
        local sig = kdoc._parse_signature_text(c[1])
        if c[2] == nil then
            assert(sig == nil or sig.name ~= "quoted", c[1])
        else
            assert(sig and sig.name == c[2], c[1] .. " " .. vim.inspect(sig))
            assert(vim.deep_equal(sig.params, c[3]), c[1] .. " " .. vim.inspect(sig))
            assert(sig.has_return == c[4], c[1] .. " " .. vim.inspect(sig))
        end
    end
end)

local diagnostics = require "droid.lsp.diagnostics"
diagnostics.setup()

check("hints toggle does not bring back reset diagnostics", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b" })
    vim.bo[buf].filetype = "kotlin"
    local ns = vim.api.nvim_create_namespace "droid-test"
    vim.diagnostic.set(ns, buf, {
        { lnum = 0, col = 0, message = "hint", severity = vim.diagnostic.severity.HINT },
    })
    diagnostics.toggle_hints() -- hide
    assert(#vim.diagnostic.get(buf, { namespace = ns }) == 0)
    vim.diagnostic.reset(ns, buf)
    diagnostics.toggle_hints() -- show
    assert(#vim.diagnostic.get(buf, { namespace = ns }) == 0, "reset diagnostics came back")
end)

-- An in-process LSP server that only answers initialize.
local function fake_server(capabilities)
    return function(dispatchers)
        local closing = false
        return {
            request = function(method, _, callback)
                if method == "initialize" then
                    callback(nil, { capabilities = capabilities })
                else
                    callback(nil, nil)
                end
                return true, 1
            end,
            notify = function(method)
                if method == "exit" then
                    closing = true
                    dispatchers.on_exit(0, 0)
                end
                return true
            end,
            is_closing = function()
                return closing
            end,
            terminate = function()
                closing = true
                dispatchers.on_exit(0, 15)
            end,
        }
    end
end

local folding = require "droid.lsp.folding"
folding.setup()

local function attach(name)
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_buf(buf)
    local id = vim.lsp.start({
        name = name,
        cmd = fake_server { foldingRangeProvider = true },
        root_dir = vim.fn.getcwd(),
    }, { bufnr = buf })
    vim.wait(2000, function()
        return #vim.lsp.get_clients { bufnr = buf } > 0
    end)
    vim.wait(100)
    return buf, id
end

check("folding leaves other servers' buffers alone", function()
    attach "lua_ls"
    assert(vim.wo.foldmethod ~= "expr", vim.wo.foldmethod)
end)

check("folding takes over kotlin_ls buffers and gives them back on detach", function()
    local _, id = attach "kotlin_ls"
    assert(vim.wo.foldmethod == "expr", vim.wo.foldmethod)
    vim.lsp.get_client_by_id(id):stop()
    vim.wait(2000, function()
        return vim.wo.foldmethod ~= "expr"
    end)
    assert(vim.wo.foldmethod == "manual", vim.wo.foldmethod)
end)

local cli = require "droid.backends.android_cli"

-- Output captured from android-cli 1.0.16486076.
check("docs search output parses into titles and kb:// URLs", function()
    local results = cli._parse_docs_search(table.concat({
        "Waiting for index to be ready...",
        "Searching docs for: logcat",
        "1. Logcat",
        "   URL: kb://android/tools/logcat",
        "   Logcat is a command-line tool used to view system messages...",
        "",
        "2. Android Studio Dolphin | 2021.3.1 (Sep 2022)",
        "   URL: kb://android/studio/releases/past-releases/as-dolphin-release-notes",
        "   Discover what's new in Android Studio Dolphin....",
    }, "\n"))
    assert(
        vim.deep_equal(results, {
            { title = "Logcat", url = "kb://android/tools/logcat" },
            {
                title = "Android Studio Dolphin | 2021.3.1 (Sep 2022)",
                url = "kb://android/studio/releases/past-releases/as-dolphin-release-notes",
            },
        }),
        vim.inspect(results)
    )
end)

check("docs fetch output drops the progress and header lines", function()
    local body = cli._parse_docs_fetch(table.concat({
        "Waiting for index to be ready...",
        "Fetching docs from: kb://android/tools/logcat",
        "Title: Logcat",
        "URL: kb://android/tools/logcat",
        "----------------------------------------",
        "Logcat is a command-line tool.",
    }, "\n"))
    assert(body == "# Logcat\n\nLogcat is a command-line tool.", vim.inspect(body))
end)

-- A fake `android` that, like android-cli 1.0, exits 0 whether or not it
-- creates anything. FAKE_CREATE_OK decides, and created AVDs go to a list.
local cli_dir = vim.fn.tempname()
vim.fn.mkdir(cli_dir, "p")
local cli_args = cli_dir .. "/args"
local cli_avds = cli_dir .. "/avds"
vim.fn.writefile({}, cli_avds)
vim.fn.writefile({
    "#!/bin/sh",
    -- droid passes the SDK it detected. Record it, then read the command.
    'case "$1" in --sdk=*) echo "$1" > ' .. cli_dir .. "/sdk; shift ;; esac",
    'case "$*" in',
    "-V) echo 1.0.1 ;;",
    '"emulator list") cat ' .. cli_avds .. " ;;",
    '"emulator create --list-profiles") echo medium_phone ;;',
    '"emulator create "*) echo "$*" > ' .. cli_args .. "",
    '  if [ -n "$FAKE_CREATE_OK" ]; then echo "$3" >> ' .. cli_avds .. '; echo "Successfully created device"',
    '  else echo "Error: no system image"; fi ;;',
    '"create --list") printf "Template name   Template description   Tags\\nempty-activity (default)   Empty Activity   compose\\n\\nA new version of Android CLI is available (9.9).\\n" ;;',
    '"create --name="*) echo "$*" > ' .. cli_args .. " ;;",
    '"sdk list"*) printf "Installed packages:\\n  platform-tools   37.0.1   Android SDK Platform-Tools\\n"; [ -f '
        .. cli_dir
        .. '/pkg ] && printf "  platforms/android-34   3.0.0   Android SDK Platform 34\\n"',
    '  case "$*" in *--all*) printf "Available packages:\\n  platforms/android-34   3.0.0   Android SDK Platform 34\\n  ndk/30   30.0   NDK\\n" ;; esac ;;',
    -- Like the real CLI, install exits 0 whether or not it installed anything.
    '"sdk install "*) echo "$*" > ' .. cli_args .. '; [ -n "$FAKE_SDK_OK" ] && touch ' .. cli_dir .. "/pkg ;;",
    '"sdk remove "*) echo "$*" > ' .. cli_args .. "; rm -f " .. cli_dir .. "/pkg ;;",
    '"layout "*) echo "$*" > ' .. cli_args .. " ;;",
    '"emulator remove "*)',
    '  if [ -n "$FAKE_REMOVE_OK" ]; then grep -vx "$3" '
        .. cli_avds
        .. " > "
        .. cli_avds
        .. ".new; mv "
        .. cli_avds
        .. ".new "
        .. cli_avds,
    '  else echo "Device $3 is running"; fi ;;',
    "esac",
}, cli_dir .. "/android")
vim.uv.fs_chmod(cli_dir .. "/android", tonumber("755", 8))
vim.env.PATH = cli_dir .. ":" .. vim.env.PATH
config.setup { android_cli = true }
cli.reset_cache()

local notes = {}
vim.notify = function(msg)
    table.insert(notes, msg)
end
-- Answers by prompt, else the first item.
local selects = {}
local answers = {}
vim.ui.select = function(items, opts, on_choice)
    table.insert(selects, { prompt = opts.prompt, items = vim.list_slice(items) })
    local answer = answers[opts.prompt]
    if answer == nil then
        answer = items[1]
    end
    on_choice(answer)
end

local function create(ok)
    vim.env.FAKE_CREATE_OK = ok and "1" or nil
    notes = {}
    require("droid.android").create_emulator()
    vim.wait(5000, function()
        return table.concat(notes, "\n"):find("Emulator", 1, true) ~= nil
            and #notes > 0
            and (notes[#notes]:find("created", 1, true) or notes[#notes]:find("not created", 1, true))
    end)
    return notes[#notes] or ""
end

check("emulator create passes the profile as an argument", function()
    create(true)
    assert(vim.fn.readfile(cli_args)[1] == "emulator create medium_phone", vim.inspect(vim.fn.readfile(cli_args)))
end)

check("emulator create shows the CLI output in the panel and reports the AVD", function()
    vim.fn.writefile({}, cli_avds)
    local msg = create(true)
    assert(msg:find("Emulator created: medium_phone", 1, true), msg)
    local buffer = require "droid.buffer"
    local panel = table.concat(vim.api.nvim_buf_get_lines(buffer.buffer_id, 0, -1, false), "\n")
    assert(buffer.buffer_type == "task" and panel:find("Successfully created device", 1, true), panel)
end)

check("emulator create reports a failure the CLI exits 0 for", function()
    vim.fn.writefile({}, cli_avds)
    local msg = create(false)
    assert(msg:find("Emulator not created: Error: no system image", 1, true), msg)
end)

check("the CLI's update notice is not read as emulator names", function()
    local names = cli._parse_id_list(table.concat({
        "medium_tablet",
        "medium_phone",
        "",
        "A new version of Android CLI is available (1.0.16500706).",
        "Please run 'android update' to install it.",
    }, "\n"))
    assert(vim.deep_equal(names, { "medium_tablet", "medium_phone" }), vim.inspect(names))
end)

-- Open :DroidEmulator's picker, choose "- Delete Emulator", then `avd`, then
-- answer the confirmation with `confirm`. Returns the last notification.
local function delete(avd, confirm, remove_ok)
    vim.fn.writefile({ "medium_phone", "medium_tablet" }, cli_avds)
    vim.env.FAKE_REMOVE_OK = remove_ok and "1" or nil
    notes, selects = {}, {}
    answers = {
        ["Select Emulator to launch:"] = "- Delete Emulator",
        ["Select emulator to delete:"] = avd,
        [("Delete emulator %s? Its data is lost"):format(avd)] = confirm,
    }
    require("droid.android").launch_emulator()
    vim.wait(3000, function()
        return #notes > 0
    end)
    answers = {}
    return notes[#notes] or "", vim.fn.readfile(cli_avds)
end

check("deleting an emulator asks which one, confirms, then removes it", function()
    local msg, left = delete("medium_phone", "Yes", true)
    assert(msg == "Emulator deleted: medium_phone", msg)
    assert(vim.deep_equal(left, { "medium_tablet" }), vim.inspect(left))
    assert(vim.deep_equal(selects[2].items, { "medium_phone", "medium_tablet" }), vim.inspect(selects[2]))
    assert(vim.deep_equal(selects[3].items, { "No", "Yes" }), vim.inspect(selects[3]))
end)

check("declining the confirmation keeps the emulator", function()
    local msg, left = delete("medium_phone", "No", true)
    assert(msg == "" and #left == 2, msg .. vim.inspect(left))
end)

check("a delete the CLI exits 0 for but did not do is reported", function()
    local msg, left = delete("medium_phone", "Yes", false)
    assert(msg == "Emulator medium_phone not deleted: Device medium_phone is running", msg)
    assert(#left == 2, vim.inspect(left))
end)

check("with no emulators the picker offers create but not delete", function()
    vim.fn.writefile({}, cli_avds)
    selects = {}
    answers = { ["Select Emulator to launch:"] = false }
    require("droid.android").launch_emulator()
    vim.wait(2000, function()
        return #selects > 0
    end)
    answers = {}
    assert(vim.deep_equal(selects[1].items, { "+ Create New Emulator" }), vim.inspect(selects[1]))
end)

check("android-cli gets the SDK droid detected", function()
    local sdk = vim.fn.tempname()
    vim.fn.mkdir(sdk, "p")
    local android = require "droid.android"
    android._cached_sdk_path = nil
    config.get().android.android_home = sdk
    local avds
    cli.list_avds(function(list)
        avds = list
    end)
    vim.wait(3000, function()
        return avds ~= nil
    end)
    config.get().android.android_home = nil
    android._cached_sdk_path = nil
    assert(vim.fn.readfile(cli_dir .. "/sdk")[1] == "--sdk=" .. sdk, vim.inspect(vim.fn.readfile(cli_dir .. "/sdk")))
end)

check("Gradle gets ANDROID_HOME from droid only when the environment has none", function()
    local gradle = require "droid.gradle"
    local android = require "droid.android"
    local home, root = vim.env.ANDROID_HOME, vim.env.ANDROID_SDK_ROOT
    local sdk = vim.fn.tempname()
    vim.fn.mkdir(sdk, "p")
    config.get().android.android_home = sdk
    android._cached_sdk_path = nil

    vim.env.ANDROID_HOME, vim.env.ANDROID_SDK_ROOT = nil, nil
    assert(vim.deep_equal(gradle.sdk_env(), { ANDROID_HOME = sdk }), vim.inspect(gradle.sdk_env()))
    vim.env.ANDROID_HOME = "/somewhere"
    assert(gradle.sdk_env() == nil, "droid overrode the environment's ANDROID_HOME")

    vim.env.ANDROID_HOME, vim.env.ANDROID_SDK_ROOT = home, root
    config.get().android.android_home = nil
    android._cached_sdk_path = nil
end)

local lint = require "droid.lint"

check("an Android Lint report parses into quickfix items", function()
    local items = lint._parse_report(
        [[<?xml version="1.0" encoding="UTF-8"?>
<issues format="6" by="lint 8.13.0">
    <issue
        id="HardcodedText"
        severity="Warning"
        message="Use `@string` for &quot;a > b&quot; &amp; more"
        errorLine1="    <Text file=&quot;x&quot; />">
        <location
            file="/p/app/src/main/res/layout/a.xml"
            line="7"
            column="9"/>
        <location file="/p/other.xml" line="1"/>
    </issue>
    <issue id="NewApi" severity="Error" message="Needs API 31">
        <location file="src/main/A.kt"/>
    </issue>
</issues>]],
        "/p/app"
    )
    assert(#items == 2, vim.inspect(items))
    assert(items[1].filename == "/p/app/src/main/res/layout/a.xml", vim.inspect(items[1]))
    assert(items[1].lnum == 7 and items[1].col == 9 and items[1].type == "W", vim.inspect(items[1]))
    assert(items[1].text == 'Use `@string` for "a > b" & more [HardcodedText]', items[1].text)
    assert(items[2].filename == "/p/app/src/main/A.kt" and items[2].lnum == 1, vim.inspect(items[2]))
    assert(items[2].type == "E", vim.inspect(items[2]))
end)

check("project inspections skip what the editor suppresses", function()
    local file = vim.fn.tempname() .. ".kt"
    vim.fn.writefile({ "@Composable", "fun Screen() {}", "", "fun Bad() {}" }, file)
    local function problem(line, message)
        return {
            range = { start = { line = line, character = 4 }, ["end"] = { line = line, character = 7 } },
            severity = 2,
            code = "FunctionName",
            message = message,
        }
    end
    local reports =
        { { uri = vim.uri_from_fname(file), diagnostics = { problem(3, "bad\n name"), problem(1, "screen") } } }
    local items = lint._items(reports, "utf-16")
    assert(#items == 1, vim.inspect(items))
    assert(items[1].lnum == 4 and items[1].col == 5 and items[1].type == "W", vim.inspect(items[1]))
    assert(items[1].text == "bad name", items[1].text)
    assert(not lint.on_progress { token = "other", value = {} }, "swallowed another progress")
    assert(lint.on_progress { token = "droid/lint", value = {} }, "left its own reports to Neovim")
end)

check("an import counts as running until it ends", function()
    local sync = require "droid.lsp.kotlin.sync"
    sync.on_import_log({ import_progress = "off" }, { message = "Importing" })
    assert(sync.is_importing(), "not importing after the first message")
    sync.on_import_state { phase = "FINISHED" }
    assert(not sync.is_importing(), "still importing after the end")
end)

local resources = require "droid.resources"

check("Android resources are found by declaration and usage", function()
    local root = vim.fn.tempname()
    local function write(rel, lines)
        local path = vim.fs.joinpath(root, rel)
        vim.fn.mkdir(vim.fs.dirname(path), "p")
        vim.fn.writefile(lines, path)
    end
    write("app/src/main/res/values-de/strings.xml", { "<resources>", '<string name="app.title">Hallo</string>' })
    write("app/src/main/res/values/strings.xml", { "<resources>", '<string name="app.title">Hi</string>' })
    write("app/src/main/res/drawable/icon.xml", { "<vector />" })
    write("app/src/main/res/layout/a.xml", { '<View android:id="@+id/box" android:text="@string/app.title" />' })
    write("app/build/A.kt", { "R.string.app_title" })
    write("app/src/main/A.kt", { "val a = R.string.app_title", "val b = R.string.app_title_long", "android.R.id.box" })

    assert(vim.deep_equal(resources.at "R.drawable.icon", { type = "drawable", name = "icon" }))
    assert(resources.at "android.R.string.ok" == nil and resources.at "@android:string/ok" == nil)
    assert(resources.at("x = R.string.a", 1) == nil and resources.at("x = R.string.a", 6).name == "a")

    local title = { type = "string", name = "app_title" }
    local declared = resources.declarations(root, title)
    assert(#declared == 2 and declared[1].filename:find("/values/", 1, true), vim.inspect(declared))
    assert(declared[1].lnum == 2, vim.inspect(declared))
    assert(#resources.declarations(root, { type = "drawable", name = "icon" }) == 1)
    assert(#resources.declarations(root, { type = "id", name = "box" }) == 1)
    local used = resources.usages(root, title)
    assert(#used == 2 and used[1].filename:find "A.kt$" and used[1].lnum == 1, vim.inspect(used))
    assert(#resources.usages(root, { type = "id", name = "box" }) == 0)
end)

check("a declaration's name is found past its annotations", function()
    local file = vim.fn.tempname() .. ".kt"
    vim.fn.writefile({ '    @Named("x")', "    fun works() {}", "    fun work() {}" }, file)
    local range = { start = { line = 0, character = 4 }, ["end"] = { line = 2, character = 10 } }
    local at =
        require("droid.symbols")._name_position({ uri = vim.uri_from_fname(file), range = range }, "work", "utf-16")
    assert(at.line == 2 and at.character == 8, vim.inspect(at))
end)

local hover = require "droid.lsp.kotlin.hover"

check("a decompiled Compose function becomes a readable signature", function()
    local lines = hover._signature(table.concat({
        "@androidx.compose.runtime.Composable",
        '@androidx.compose.runtime.ComposableInferredTarget(scheme = "[androidx.compose.ui.UiComposable[a]]")',
        "public fun Button(onClick: () -> kotlin.Unit, sizes: kotlin.collections.Map<kotlin.Int, kotlin.Int> = COMPILED_CODE, "
            .. "content: @androidx.compose.runtime.Composable androidx.compose.foundation.layout.RowScope.() -> kotlin.Unit)"
            .. ": kotlin.Unit { /* compiled code */ }",
    }, "\n"))
    assert(
        vim.deep_equal(lines, {
            "@Composable",
            "public fun Button(",
            "    onClick: () -> Unit,",
            "    sizes: Map<Int, Int> = ...,",
            "    content: @Composable RowScope.() -> Unit,",
            "): Unit",
        }),
        vim.inspect(lines)
    )
    assert(
        vim.deep_equal(hover._signature "public fun a(): kotlin.Int { /* compiled code */ }", { "public fun a(): Int" })
    )
    assert(vim.deep_equal(hover._signature "public val b: kotlin.Int { /* compiled code */ }", { "public val b: Int" }))
end)

local popup = require "droid.popup"

check("the list at the cursor jumps to the exact place and keeps unsaved changes", function()
    local file = vim.fn.tempname() .. ".txt"
    vim.fn.writefile({ "one", "two Button()", "three Button()" }, file)
    vim.cmd.edit(vim.fn.fnameescape(file))
    vim.api.nvim_buf_set_lines(0, 0, 1, false, { "unsaved" })
    local origin, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
    local items = {
        { filename = file, lnum = 2, col = 5, text = "two Button()" },
        { filename = file, lnum = 3, col = 7, text = "  three   Button()" },
    }
    local function press(key)
        vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
    end

    popup.show("Usages of Button", items)
    local win = vim.api.nvim_get_current_win()
    assert(win ~= origin and vim.api.nvim_win_get_config(win).relative ~= "", "no floating list")
    assert(vim.api.nvim_get_current_line():find("two Button()", 1, true), vim.api.nvim_get_current_line())
    press "j<CR>"
    assert(vim.api.nvim_get_current_win() == origin and not vim.api.nvim_win_is_valid(win), "list still open")
    assert(vim.deep_equal(vim.api.nvim_win_get_cursor(0), { 3, 6 }), vim.inspect(vim.api.nvim_win_get_cursor(0)))
    assert(vim.api.nvim_get_current_buf() == buf and vim.fn.getline(1) == "unsaved" and vim.bo.modified, "lost changes")

    popup.show("Usages of Button", { items[1] })
    assert(vim.api.nvim_get_current_win() == origin, "a lone usage opened a list")
    assert(vim.deep_equal(vim.api.nvim_win_get_cursor(0), { 2, 4 }))

    popup.show("Usages of Button", items)
    press "<Esc>"
    assert(vim.api.nvim_get_current_win() == origin and vim.fn.line "." == 2, "closing moved the cursor")

    popup.show("Usages of Button", items)
    press "<C-q>"
    assert(vim.fn.getqflist({ title = 0 }).title == "Usages of Button" and #vim.fn.getqflist() == 2)
    vim.cmd "cclose"
    vim.bo[buf].modified = false
end)

check("files with the same name show their path in the list", function()
    local lines = popup._lines {
        { filename = "/p/a/Main.kt", lnum = 1, text = " x" },
        { filename = "/p/b/Main.kt", lnum = 20, text = "y" },
        { filename = "/p/b/Other.kt", lnum = 3, text = "z" },
    }
    assert(
        vim.deep_equal(lines, { "/p/a/Main.kt:1   x", "/p/b/Main.kt:20  y", "Other.kt:3       z" }),
        vim.inspect(lines)
    )
end)

local versions = require "droid.versions"

check("the newest stable version wins over previews and dates", function()
    local function latest(...)
        return versions._latest("<version>" .. table.concat({ ... }, "</version>\n<version>") .. "</version>")
    end
    local v = latest("1.9.0", "1.10.0", "1.11.0-alpha09", "1.11.0-alpha10", "20030203.000550")
    assert(v.stable == "1.10.0" and v.preview == "1.11.0-alpha10", vim.inspect(v))
    v = latest("2.0.0-RC1", "2.0.0", "2.0.0-Beta2")
    assert(v.stable == "2.0.0" and v.preview == nil, vim.inspect(v))
    v = latest("33.0.0-jre", "33.1.0-jre", "33.1.0-android")
    assert(v.stable == "33.1.0-jre" and v.preview == nil, vim.inspect(v))
    v = latest("1.0.0-alpha01", "1.0.0-alpha02")
    assert(v.stable == nil and v.preview == "1.0.0-alpha02", vim.inspect(v))
end)

check("a dependency is read from a build script or a version catalog", function()
    assert(versions._artifact 'implementation("androidx.core:core-ktx:1.13.0")' == "androidx.core:core-ktx")
    assert(
        versions._artifact 'a = { group = "androidx.core", name = "core-ktx", version.ref = "x" }'
            == "androidx.core:core-ktx"
    )
    assert(
        versions._artifact 'a = { module = "io.ktor:ktor-client-core", version.ref = "x" }'
            == "io.ktor:ktor-client-core"
    )
    assert(versions._artifact "minSdk = 24" == nil)
end)

local create = require "droid.create"

-- Output captured from android-cli 1.0.16486076.
check("project templates parse, without the CLI's update notice", function()
    local templates = create._parse_templates(table.concat({
        "Template name                           Template description    Tags",
        "empty-activity (default)                Empty Activity          compose,activity,agp-9",
        "",
        "A new version of Android CLI is available (1.0.16500706).",
        "Please run 'android update' to install it.",
    }, "\n"))
    assert(
        vim.deep_equal(templates, { { name = "empty-activity", description = "Empty Activity" } }),
        vim.inspect(templates)
    )
end)

check(":DroidCreate asks for name, id and folder, then runs android create", function()
    local dir = vim.fn.tempname()
    local inputs = {}
    local real_input = vim.ui.input
    vim.ui.input = function(opts, on_confirm)
        table.insert(inputs, opts.prompt)
        local answers_by_prompt = { ["App name: "] = "Test App", ["Create in: "] = dir }
        on_confirm(answers_by_prompt[opts.prompt] or opts.default)
    end
    notes, selects = {}, {}
    answers = { ["Switch Neovim to " .. dir .. "?"] = "Not now" }
    vim.fn.delete(cli_args)
    create.create()
    vim.wait(5000, function()
        return #notes > 0
    end)
    vim.wait(200)
    vim.ui.input = real_input
    answers = {}
    assert(vim.deep_equal(inputs, { "App name: ", "Application ID: ", "Create in: " }), vim.inspect(inputs))
    local ran = vim.fn.readfile(cli_args)[1]
    local expected = ("create --name=Test App --application-id=com.example.testapp --output=%s empty-activity"):format(
        dir
    )
    assert(ran == expected, ran)
    assert(notes[1] == "Project created in " .. dir, vim.inspect(notes))
end)

local sdk = require "droid.sdk"

-- Output captured from android-cli 1.0.16486076.
check("SDK package lists parse, including pending updates", function()
    local packages = sdk._parse_packages(table.concat({
        "Installed packages:",
        "  emulator                                  37.1.11         ->        37.2.12  Android Emulator                                 ",
        "  platforms/android-36                      2.0.0                              Android SDK Platform 36                          ",
        "Available packages:",
        "  add-ons/addon-google_apis-google-10       2.0.0                              Google APIs         ",
        "",
        "A new version of Android CLI is available (1.0.16500706).",
    }, "\n"))
    assert(
        vim.deep_equal(packages.installed, {
            { path = "emulator", version = "37.1.11", update = "37.2.12", description = "Android Emulator" },
            { path = "platforms/android-36", version = "2.0.0", description = "Android SDK Platform 36" },
        }),
        vim.inspect(packages.installed)
    )
    assert(#packages.available == 1 and packages.available[1].path == "add-ons/addon-google_apis-google-10")
end)

local function sdk_run(args, ok)
    vim.env.FAKE_SDK_OK = ok and "1" or nil
    notes, selects = {}, {}
    vim.fn.delete(cli_args)
    sdk.run(args)
    vim.wait(5000, function()
        return #notes > 0 and notes[#notes]:find("installed: ", 1, true) ~= nil
    end)
    return notes[#notes] or ""
end

check(":DroidSdk install picks from the available packages and confirms the install", function()
    vim.fn.delete(cli_dir .. "/pkg")
    local msg = sdk_run({ "install" }, true)
    assert(selects[1] and #selects[1].items == 2, vim.inspect(selects))
    assert(vim.fn.readfile(cli_args)[1] == "sdk install platforms/android-34", vim.inspect(vim.fn.readfile(cli_args)))
    assert(msg == "SDK package installed: platforms/android-34", msg)
end)

check(":DroidSdk install reports a package the CLI exits 0 for but did not install", function()
    vim.fn.delete(cli_dir .. "/pkg")
    local msg = sdk_run({ "install", "platforms/android-34" }, false)
    assert(msg:find("SDK package not installed: platforms/android-34", 1, true), msg)
end)

check(":DroidSdk remove picks an installed package and asks before removing", function()
    vim.fn.writefile({}, cli_dir .. "/pkg")
    answers = { ["Select SDK package to remove:"] = false }
    notes, selects = {}, {}
    sdk.run { "remove" }
    vim.wait(3000, function()
        return #selects > 0
    end)
    assert(#selects[1].items == 2, vim.inspect(selects))
    -- Pick the second package, then decline: nothing is removed.
    answers = {}
    local real = vim.ui.select
    vim.ui.select = function(items, opts, on_choice)
        table.insert(selects, { prompt = opts.prompt, items = vim.list_slice(items) })
        on_choice(opts.prompt == "Select SDK package to remove:" and items[2] or "No")
    end
    selects = {}
    sdk.run { "remove" }
    vim.wait(3000, function()
        return #selects >= 2
    end)
    vim.wait(300)
    vim.ui.select = real
    assert(selects[2].prompt == "Remove SDK package platforms/android-34?", vim.inspect(selects[2]))
    assert(vim.uv.fs_stat(cli_dir .. "/pkg"), "the package was removed after answering No")
end)

check("layout asks the CLI for pretty JSON from one device, full on request", function()
    vim.fn.delete(cli_args)
    local done
    cli.layout({ output = "/tmp/out.json", device = "emulator-5554", full = true }, function(ok)
        done = ok
    end)
    vim.wait(3000, function()
        return done ~= nil
    end)
    local ran = vim.fn.readfile(cli_args)[1]
    assert(done == true and ran == "layout --pretty --output=/tmp/out.json --device=emulator-5554 --full", ran)
end)

local kotlin_lsp = require "droid.lsp.kotlin"

check("the jetbrains.kotlin section carries every inlay hint as a flat key", function()
    local res = kotlin_lsp._workspace_configuration({ inlay_hints = { call_chains = true, parameters = false } }, {
        { section = "jetbrains.kotlin" },
        { section = "hints.call.chains" },
        { section = "unknown" },
    })
    local all = res[1]
    assert(all["hints.call.chains"] == true, vim.inspect(all))
    assert(all["hints.parameters"] == false, vim.inspect(all))
    assert(all["hints.parameters.compiled"] == true, vim.inspect(all))
    assert(all["hints.parameters.excluded"] == false, vim.inspect(all))
    assert(all["hints.type.property"] and all["hints.type.variable"] and all["hints.value.ranges"], vim.inspect(all))
    assert(res[2] == true and res[3] == vim.NIL, vim.inspect(res))
end)

check("jvm_args reach the launcher through IJ_JAVA_OPTIONS", function()
    vim.env.IJ_JAVA_OPTIONS = nil
    assert(kotlin_lsp._launch_env {} == nil)
    assert(kotlin_lsp._launch_env({ jvm_args = { "-Xmx4g", "-Dx=1" } }).IJ_JAVA_OPTIONS == "-Xmx4g -Dx=1")
    vim.env.IJ_JAVA_OPTIONS = "-Dkeep=1"
    assert(kotlin_lsp._launch_env({ jvm_args = { "-Xmx4g" } }).IJ_JAVA_OPTIONS == "-Dkeep=1 -Xmx4g")
    vim.env.IJ_JAVA_OPTIONS = nil
end)

local install = require "droid.lsp.shared.install"

check("a set $KOTLIN_LSP_DIR wins over a Mason install", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local real = install.is_mason_installed
    install.is_mason_installed = function()
        return true
    end
    vim.env.DROID_TEST_LSP_DIR = dir
    local pkg = { mason_name = "kotlin-lsp", env_var = "DROID_TEST_LSP_DIR", binaries = {} }
    local found = install.find(pkg)
    assert(found.type == "env" and found.path == dir, vim.inspect(found))
    vim.env.DROID_TEST_LSP_DIR = nil
    assert(install.find(pkg).type == "mason")
    install.is_mason_installed = real
end)

check("stop_and_wait runs its callback only after the server process exits", function()
    -- A fake server: answers initialize, takes 600ms to exit after shutdown.
    local script = vim.fn.tempname() .. ".lua"
    vim.fn.writefile({
        "local function read()",
        "  local len",
        "  while true do",
        "    local l = io.read('*l')",
        "    if not l then os.exit(0) end",
        "    l = l:gsub('\\r$', '')",
        "    if l == '' then break end",
        "    len = tonumber(l:match('Content%-Length: (%d+)')) or len",
        "  end",
        "  return vim.json.decode(io.read(len))",
        "end",
        "local function send(t)",
        "  local s = vim.json.encode(t)",
        "  io.write('Content-Length: ' .. #s .. '\\r\\n\\r\\n' .. s)",
        "  io.flush()",
        "end",
        "while true do",
        "  local m = read()",
        "  if m.method == 'initialize' then send({ jsonrpc = '2.0', id = m.id, result = { capabilities = {} } }) end",
        "  if m.method == 'shutdown' then send({ jsonrpc = '2.0', id = m.id, result = vim.NIL }) end",
        "  if m.method == 'exit' then vim.uv.sleep(600) os.exit(0) end",
        "end",
    }, script)
    local id = vim.lsp.start({ name = "droid_fake", cmd = { vim.v.progpath, "-l", script } }, { attach = false })
    assert(vim.wait(5000, function()
        local c = vim.lsp.get_client_by_id(id)
        return c and c.initialized
    end))
    local lsp_client = require "droid.lsp.client"
    local done_at, started = nil, vim.uv.now()
    lsp_client.stop_and_wait({ vim.lsp.get_client_by_id(id) }, function()
        done_at = vim.uv.now()
    end)
    assert(vim.wait(10000, function()
        return done_at ~= nil
    end))
    assert(vim.lsp.get_client_by_id(id) == nil)
    assert(done_at - started >= 500, "returned before the process exited: " .. (done_at - started) .. "ms")
end)

check("kotlin-lsp starts through lsp-router unless shared_server is false", function()
    local routed = kotlin_lsp._server_cmd("/s/bin/intellij-server", "/ws", {}, "/s/bin/lsp-router")
    assert(
        vim.deep_equal(
            routed,
            { "/s/bin/lsp-router", "--server-launcher", "/s/bin/intellij-server", "--system-path", "/ws", "--" }
        ),
        vim.inspect(routed)
    )
    local own = { "/s/bin/intellij-server", "--stdio", "--system-path", "/ws" }
    assert(
        vim.deep_equal(
            kotlin_lsp._server_cmd("/s/bin/intellij-server", "/ws", { shared_server = false }, "/s/bin/lsp-router"),
            own
        )
    )
    assert(vim.deep_equal(kotlin_lsp._server_cmd("/s/bin/intellij-server", "/ws", {}, false), own))
end)

check("a client with no workspace root gets its own server, the router refuses it", function()
    local own = { "/bin/cat" }
    assert(kotlin_lsp._cmd_for_root(own, own) == own)
    local cmd = kotlin_lsp._cmd_for_root({ "/nonexistent/lsp-router" }, own)
    assert(type(cmd) == "function")
    local started
    local real_start = vim.lsp.rpc.start
    vim.lsp.rpc.start = function(argv)
        started = argv
        return {}
    end
    cmd({}, { root_dir = nil })
    assert(started == own)
    cmd({}, { root_dir = "/p" })
    assert(started[1] == "/nonexistent/lsp-router")
    vim.lsp.rpc.start = real_start
end)

check("the shared server's pid comes from the router's port file", function()
    local root = "/tmp/droid-test-root-" .. vim.fn.getpid()
    local file = kotlin_lsp._port_file(root)
    assert(vim.fs.basename(file) == vim.fn.sha256(root):sub(1, 16) .. ".port", file)
    assert(kotlin_lsp._shared_server_pid(root) == nil)
    vim.fn.mkdir(vim.fs.dirname(file), "p")
    vim.fn.writefile({ "35137", "1133797", "ILS-271.2085.0" }, file)
    assert(kotlin_lsp._shared_server_pid(root) == 1133797)
    vim.fn.delete(file)
end)

local droid_dap = require "droid.lsp.dap"

check("dap launch arguments carry the tool and absolute paths, and read the env file", function()
    local env_file = vim.fn.tempname()
    vim.fn.writefile({ "# comment", "export A=1", 'B="two words"', "C=3 # trailing" }, env_file)
    local args = assert(droid_dap._launch_arguments({
        type = "intellij_gradle",
        request = "launch",
        mainClass = "MainKt",
        cwd = "app",
        envFile = env_file,
        env = { A = "override" },
        gradleArgs = { "--offline" },
    }, "/proj"))
    assert(args.tool == "gradle" and args.cwd == "/proj/app", vim.inspect(args))
    assert(vim.deep_equal(args.env, { A = "override", B = "two words", C = "3" }), vim.inspect(args.env))
    assert(args.envFile == nil and vim.deep_equal(args.toolArgs, { "--offline" }))
    assert(args.console == "internalConsole")

    local legacy =
        droid_dap._launch_arguments({ type = "intellij_debugger", request = "launch", mainClass = "X" }, "/p")
    assert(legacy.tool == "java")
    local missing, err = droid_dap._launch_arguments({ type = "intellij_jvm", request = "launch" }, "/p")
    assert(missing == nil and err:find "mainClass", err)
    vim.fn.delete(env_file)
end)

local ext = require "droid.lsp.kotlin.extensions"

check("kotlin-lsp gets lazy intentions, the inspection profile and the intellij capabilities", function()
    local opts = kotlin_lsp._init_options {}
    assert(opts.lazyIntentions == true and opts.importInspectionProfile == true, vim.inspect(opts))
    assert(kotlin_lsp._init_options({ jdk_for_symbol_resolution = "/jdk" }).defaultSdk == "/jdk")
    for _, cap in ipairs { "conflictView", "actionChooser", "copyToClipboard", "runEditorCommand" } do
        assert(ext.capabilities[cap] == true, cap)
    end
end)

check("showConflicts lists conflicts in quickfix and answers the user's choice", function()
    local params = {
        title = "Problems detected",
        continueLabel = "Continue",
        cancelLabel = "Cancel",
        conflicts = {
            {
                messages = { "Name clash", "with x" },
                location = { uri = "file:///p/A.kt", range = { start = { line = 2, character = 4 } } },
            },
            { messages = { "In a library" }, location = vim.NIL },
        },
    }
    local real = vim.fn.confirm
    local asked
    vim.fn.confirm = function(msg, choices)
        asked = msg .. "\n" .. choices
        return 1
    end
    assert(ext.show_conflicts(nil, params).decision == "continue")
    vim.fn.confirm = function()
        return 0
    end
    assert(ext.show_conflicts(nil, params).decision == "cancel")
    vim.fn.confirm = real
    assert(asked:find("A.kt:3: Name clash with x", 1, true) and asked:find("&Continue", 1, true), asked)
    local qf = vim.fn.getqflist()
    assert(#qf == 2 and qf[1].lnum == 3 and qf[1].col == 5 and qf[2].text == "In a library", vim.inspect(qf))
end)

check("runEditorCommand runs a known command only for the current buffer", function()
    local ran = 0
    ext.editor_commands["test.cmd"] = function()
        ran = ran + 1
    end
    ext.run_editor_command(nil, { command = "test.cmd", uri = vim.uri_from_bufnr(0) })
    ext.run_editor_command(nil, { command = "test.cmd", uri = "file:///elsewhere.kt" })
    ext.run_editor_command(nil, { command = "unknown.cmd" })
    vim.wait(100)
    assert(ran == 1, ran)
    ext.editor_commands["test.cmd"] = nil
end)

check("copyToClipboard fills the unnamed register", function()
    ext.copy_to_clipboard(nil, { content = "com.example.Foo" })
    assert(vim.fn.getreg '"' == "com.example.Foo")
end)

local related = require "droid.lsp.kotlin.related_tests"

check("Go to Test drops a whole-file target its declaration already covers", function()
    local function loc(uri, l1, c1, l2, c2)
        return { uri = uri, range = { start = { line = l1, character = c1 }, ["end"] = { line = l2, character = c2 } } }
    end
    local t = related._targets {
        loc("file:///p/Calculator.kt", 0, 0, 0, 0),
        loc("file:///p/Calculator.kt", 0, 6, 0, 16),
        loc("file:///p/OnlyFile.kt", 0, 0, 0, 0),
    }
    assert(#t == 2 and t[1].range.start.character == 6 and t[2].uri == "file:///p/OnlyFile.kt", vim.inspect(t))
    assert(related._no_results_message { isTest = false, sourceName = "Calculator" } == "No tests found for Calculator")
    assert(related._no_results_message { isTest = true, sourceName = vim.NIL } == "No test subjects found")
end)

local super = require "droid.lsp.kotlin.super_declarations"

check("Go to Super notifies for none, jumps for one and picks for several", function()
    local loc = function(uri, line)
        return {
            uri = uri,
            range = { start = { line = line, character = 0 }, ["end"] = { line = line, character = 3 } },
        }
    end
    local notified, shown, picked
    local saved_notify, saved_show, saved_select = vim.notify, vim.lsp.util.show_document, vim.ui.select
    vim.notify = function(msg)
        notified = msg
    end
    vim.lsp.util.show_document = function(l)
        shown = l
    end
    vim.ui.select = function(items)
        picked = items
    end

    super._show({ { targets = {} } }, "utf-16")
    assert(notified == super.NO_RESULTS, tostring(notified))
    super._show(vim.NIL, "utf-16")

    local a = loc("file:///p/Base.kt", 4)
    super._show({ { targets = { { location = a, implements = false } } } }, "utf-16")
    assert(shown == a, vim.inspect(shown))

    local b = loc("file:///p/Iface.kt", 2)
    super._show(
        { { targets = { { location = a, implements = false }, { location = b, implements = true } } } },
        "utf-16"
    )
    assert(picked and #picked == 2 and picked[2] == b, vim.inspect(picked))

    vim.notify, vim.lsp.util.show_document, vim.ui.select = saved_notify, saved_show, saved_select
end)

check("init options carry runMainCodeLens and the completion case sensitivity", function()
    local opts = kotlin_lsp._init_options {}
    assert(opts.runMainCodeLens == true, vim.inspect(opts))
    assert(opts.runTestCodeLens == true, vim.inspect(opts))
    assert(opts.completion == nil, vim.inspect(opts))
    local set = kotlin_lsp._init_options { completion_case_sensitivity = "none" }
    assert(set.completion and set.completion.caseSensitivity == "none", vim.inspect(set))
end)

check("run-main lens arguments become a launch configuration", function()
    local droid_dap_lens = require "droid.lsp.dap"
    local g = droid_dap_lens._run_main_config {
        mainClass = "com.example.AppKt",
        uri = "file:///p/app/src/main/kotlin/App.kt",
        noDebug = true,
        tool = "gradle",
    }
    assert(g.type == "intellij_gradle" and g.request == "launch", vim.inspect(g))
    assert(g.name == "AppKt" and g.mainClass == "com.example.AppKt", vim.inspect(g))
    assert(g.file == "/p/app/src/main/kotlin/App.kt" and g.tool == "gradle" and g.noDebug == true, vim.inspect(g))

    local j = droid_dap_lens._run_main_config { mainClass = "Main", noDebug = false, tool = vim.NIL }
    assert(j.type == "intellij_jvm" and j.name == "Main" and j.noDebug == false, vim.inspect(j))
    assert(j.file == nil and j.tool == nil, vim.inspect(j))
end)

check("clear cache remembers the index, guards the delete and clears on yes", function()
    local kl = require "droid.lsp.kotlin"
    local tmp = vim.fn.tempname()
    local ws = tmp .. "/ws"
    local index = tmp .. "/index/kotlin-server"
    vim.fn.mkdir(index, "p")

    kl._remember_index_dir({ server_capabilities = { experimental = {} } }, ws)
    assert(kl._known_index_dir(ws) == nil)
    kl._remember_index_dir({ server_capabilities = { experimental = { indexDir = index } } }, ws)
    assert(kl._known_index_dir(ws) == index, tostring(kl._known_index_dir(ws)))

    assert(kl._deletable(index))
    for _, bad in ipairs { "/", vim.env.HOME, "relative/dir", tmp .. "/missing" } do
        assert(not kl._deletable(bad), tostring(bad))
    end
    assert(not kl._deletable(nil))

    -- clear_cache keys the workspace on the cwd, inside droid's cache dir.
    local saved_cache, saved_start, saved_confirm = kl.workspace_cache_dir, kl.start, vim.fn.confirm
    local started = 0
    kl.workspace_cache_dir = function()
        return tmp .. "/cache"
    end
    kl.start = function()
        started = started + 1
    end
    local own_ws = tmp .. "/cache/" .. vim.fn.sha256(vim.fn.getcwd()):sub(1, 16)
    kl._remember_index_dir({ server_capabilities = { experimental = { indexDir = index } } }, own_ws)

    vim.fn.confirm = function()
        return 2
    end
    kl.clear_cache()
    assert(vim.fn.isdirectory(index) == 1 and started == 0)

    vim.fn.confirm = function()
        return 1
    end
    kl.clear_cache()
    assert(vim.fn.isdirectory(index) == 0 and started == 1)

    kl.workspace_cache_dir, kl.start, vim.fn.confirm = saved_cache, saved_start, saved_confirm
    vim.fn.delete(tmp, "rf")
end)

check("clean workspace deletes the remembered indexes and the cache", function()
    local kl = require "droid.lsp.kotlin"
    local tmp = vim.fn.tempname()
    local cache = tmp .. "/cache"
    local index = tmp .. "/index/kotlin-server"
    vim.fn.mkdir(index, "p")
    kl._remember_index_dir({ server_capabilities = { experimental = { indexDir = index } } }, cache .. "/abc")

    local saved_cache = kl.workspace_cache_dir
    kl.workspace_cache_dir = function()
        return cache
    end
    require("droid.lsp").clean_workspace()
    kl.workspace_cache_dir = saved_cache

    assert(vim.fn.isdirectory(index) == 0, "index kept")
    assert(vim.fn.isdirectory(cache) == 0, "cache kept")
    vim.fn.delete(tmp, "rf")
end)

check("thread dump opens the answer in a buffer and warns without the capability", function()
    local droid_dap_dump = require "droid.lsp.dap"
    assert(select(2, droid_dap_dump._thread_dump_lines {}) ~= nil)
    local lines = assert(droid_dap_dump._thread_dump_lines { text = "main\n  at A.kt:1" })
    assert(#lines == 2 and lines[2] == "  at A.kt:1", vim.inspect(lines))

    local warned
    local saved_notify = vim.notify
    vim.notify = function(msg)
        warned = msg
    end
    local session = {
        capabilities = { supportsThreadDumpRequest = true },
        request = function(_, command, _, cb)
            assert(command == "intellij/threadDump")
            cb(nil, { text = "Thread main\n  at Main.kt:3" })
        end,
    }
    package.loaded.dap = {
        session = function()
            return session
        end,
    }
    droid_dap_dump.thread_dump()
    vim.wait(100)
    local found
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_get_name(b):find("droid://thread-dump/", 1, true) then
            found = vim.api.nvim_buf_get_lines(b, 0, -1, false)
        end
    end
    assert(found and found[1] == "Thread main", vim.inspect(found))

    session.capabilities = {}
    warned = nil
    droid_dap_dump.thread_dump()
    assert(warned and warned:find("cannot dump", 1, true), tostring(warned))

    package.loaded.dap = nil
    vim.notify = saved_notify
end)

local sync_extras = require "droid.lsp.kotlin.sync"

check("import status warns once per dismissed build-tool prompt", function()
    local warnings = 0
    local saved_notify = vim.notify
    vim.notify = function()
        warnings = warnings + 1
    end
    local function status(dismissed)
        sync_extras.on_import_status {
            blockedFolders = {
                {
                    folderUri = "file:///p/both/",
                    reason = "ambiguousBuildSystem",
                    candidates = { "gradle", "maven" },
                    dismissed = dismissed,
                },
            },
        }
    end
    status(false)
    status(true)
    status(true)
    assert(warnings == 1, tostring(warnings))
    status(false)
    status(true)
    assert(warnings == 2, tostring(warnings))
    vim.notify = saved_notify
end)

check("import state ends an open import progress by phase", function()
    local client = require "droid.lsp.client"
    local saved_kotlin, saved_progress = client.kotlin, vim.lsp.handlers["$/progress"]
    local last
    client.kotlin = function()
        return { id = 1 }
    end
    vim.lsp.handlers["$/progress"] = function(_, params)
        last = params.value
    end
    local cases = {
        { { phase = "CANCELLED" }, "Project import cancelled" },
        { { phase = "FAILED", message = "boom" }, "Project import failed, see :DroidLspLog" },
        {
            { phase = "FINISHED", folders = { { status = "BLOCKED" } } },
            "Project import paused until a build tool is chosen",
        },
        { { phase = "FINISHED" }, "Project import complete" },
    }
    for _, case in ipairs(cases) do
        sync_extras.on_import_log({}, { message = "Importing" })
        sync_extras.on_import_state(case[1])
        assert(last.kind == "end" and last.message == case[2], vim.inspect(last))
    end
    last = nil
    sync_extras.on_import_state { phase = "FINISHED" }
    assert(last == nil, vim.inspect(last))
    client.kotlin, vim.lsp.handlers["$/progress"] = saved_kotlin, saved_progress
end)

check("import progress skips stack frames", function()
    local client = require "droid.lsp.client"
    local saved_kotlin, saved_progress = client.kotlin, vim.lsp.handlers["$/progress"]
    local calls = {}
    client.kotlin = function()
        return { id = 1 }
    end
    vim.lsp.handlers["$/progress"] = function(_, params)
        calls[#calls + 1] = params.value
    end
    sync_extras.on_import_state { phase = "CANCELLED" }
    calls = {}
    sync_extras.on_import_log({}, { tool = "Gradle", message = "\tat org.gradle.A.run(A.java:1)\n\t... 12 more" })
    assert(#calls == 0, vim.inspect(calls))
    sync_extras.on_import_log({}, { tool = "Gradle", message = "BUILD FAILED\n\tat org.gradle.A.run(A.java:1)" })
    assert(#calls == 1 and calls[1].kind == "begin" and calls[1].message == "[Gradle] BUILD FAILED", vim.inspect(calls))
    sync_extras.on_import_log({}, { tool = "Gradle", message = "    at org.gradle.B.run(B.java:2)" })
    assert(#calls == 1, vim.inspect(calls))
    sync_extras.on_import_log({}, { tool = "Gradle", failed = true, message = "\tat org.gradle.C.run(C.java:3)" })
    assert(#calls == 2 and calls[2].kind == "end", vim.inspect(calls))
    client.kotlin, vim.lsp.handlers["$/progress"] = saved_kotlin, saved_progress
end)

check("stopping kotlin-lsp ends droid's debug sessions first", function()
    local droid_dap_end = require "droid.lsp.dap"
    local sent = {}
    local function session(type, closed)
        return {
            config = { type = type },
            closed = closed,
            request = function(_, command, args, cb)
                sent[#sent + 1] = type .. ":" .. command .. ":" .. tostring(args.terminateDebuggee)
                vim.schedule(function()
                    cb(nil, {})
                end)
            end,
        }
    end
    package.loaded.dap = {
        sessions = function()
            return { session "intellij_gradle", session "python", session("intellij_jvm", true) }
        end,
    }
    local t0 = vim.uv.hrtime()
    droid_dap_end.end_sessions(3000)
    assert(#sent == 1 and sent[1] == "intellij_gradle:disconnect:true", vim.inspect(sent))
    assert((vim.uv.hrtime() - t0) / 1e6 < 1000, "kept waiting after the answer")
    package.loaded.dap = nil
    droid_dap_end.end_sessions(3000)

    local saved_end, called = droid_dap_end.end_sessions, false
    droid_dap_end.end_sessions = function()
        called = true
    end
    local done = false
    require("droid.lsp.kotlin").stop(function()
        done = true
    end)
    vim.wait(2000, function()
        return done
    end)
    droid_dap_end.end_sessions = saved_end
    assert(called and done, vim.inspect { called = called, done = done })
end)

check("thread dump explains a canceled answer", function()
    local droid_dap_cancel = require "droid.lsp.dap"
    local warned
    local saved_notify = vim.notify
    vim.notify = function(msg)
        warned = msg
    end
    local answer
    local session = {
        capabilities = { supportsThreadDumpRequest = true },
        request = function(_, _, _, cb)
            cb({ message = answer }, nil)
        end,
    }
    package.loaded.dap = {
        session = function()
            return session
        end,
    }
    local function dump(message, closed)
        answer, session.closed, warned = message, closed, nil
        droid_dap_cancel.thread_dump()
        vim.wait(100)
        return warned
    end
    local open = dump("canceled", false)
    assert(open and open:find("still be starting", 1, true), tostring(open))
    local closed = dump("canceled", true)
    assert(closed == nil, tostring(closed))
    local other = dump("the VM is gone", false)
    assert(other and other:find("Cannot get the thread dump: the VM is gone", 1, true), tostring(other))
    package.loaded.dap = nil
    vim.notify = saved_notify
end)

local edit_options = require "droid.lsp.kotlin.edit_options"

check("edit options flattens the form, applies edits and cancels with an empty object", function()
    local components = {
        {
            kind = "group",
            label = "Group",
            children = {
                { kind = "checkbox", bindId = "strict", label = "<b>Strict</b> mode" },
                { kind = "number", bindId = "max", prefix = "Max length", suffix = "", min = 1, max = 200 },
            },
        },
        { kind = "radioButton", bindId = "style", key = "a", label = "Style A" },
        { kind = "radioButton", bindId = "style", key = "b", label = "Style B" },
        { kind = "separator" },
        { kind = "checkboxPanel", checkboxes = { { bindId = "inner", label = "Inner" } } },
        {
            kind = "table",
            label = "Pairs",
            columns = { { bindId = "left", name = "Left" }, { bindId = "right", name = "Right" } },
        },
    }
    local fields = edit_options._fields(components)
    local kinds = vim.tbl_map(function(f)
        return f.kind
    end, fields)
    assert(vim.deep_equal(kinds, { "checkbox", "number", "radio", "checkbox", "table" }), vim.inspect(kinds))
    assert(fields[1].label == "Strict mode" and fields[3].label == "Style A / Style B", vim.inspect(fields))
    local prefixed = edit_options._fields { { kind = "string", bindId = "namePattern", prefix = "Pattern:" } }
    assert(prefixed[1].label == "Pattern", vim.inspect(prefixed))

    -- Scripted answers: each select picks by a predicate, each input returns a string.
    local script = {}
    local saved_select, saved_input = vim.ui.select, vim.ui.input
    vim.ui.select = function(items, opts, cb)
        local step = table.remove(script, 1)
        for _, it in ipairs(items) do
            if step(it, opts.format_item(it)) then
                return cb(it)
            end
        end
        cb(nil)
    end
    vim.ui.input = function(_, cb)
        cb(table.remove(script, 1))
    end
    local function pick(text)
        return function(_, shown)
            return shown:find(text, 1, true) == 1
        end
    end

    local params = {
        title = "Options",
        components = components,
        values = { strict = false, max = 80, style = "a", inner = true, left = { "x" }, right = { vim.NIL } },
        okLabel = "OK",
        cancelLabel = "Cancel",
    }
    script = {
        pick "Strict mode",
        pick "Max length",
        "120",
        pick "Pairs",
        pick "Add row",
        "k | v",
        pick "Done",
        pick "OK",
    }
    local result = coroutine.wrap(function()
        return edit_options.handler(nil, params)
    end)()
    local v = result.values
    assert(v.strict == true and v.max == 120 and v.style == "a", vim.inspect(v))
    assert(vim.deep_equal(v.left, { "x", "k" }) and vim.deep_equal(v.right, { "", "v" }), vim.inspect(v))

    script = { pick "Cancel" }
    local cancelled = coroutine.wrap(function()
        return edit_options.handler(nil, params)
    end)()
    assert(next(cancelled) == nil and vim.json.encode(cancelled) == "{}", vim.inspect(cancelled))

    vim.ui.select, vim.ui.input = saved_select, saved_input
end)

check("inspection profile edits are written, unless the user had unsaved changes", function()
    local ext_profiles = require "droid.lsp.kotlin.extensions"
    local dir = vim.fn.tempname() .. "/.idea/inspectionProfiles"
    vim.fn.mkdir(dir, "p")
    local profile = dir .. "/Project_Default.xml"
    local paths = ext_profiles._profile_paths {
        changes = { [vim.uri_from_fname "/p/src/A.kt"] = {} },
        documentChanges = {
            { kind = "create", uri = vim.uri_from_fname(profile) },
            { textDocument = { uri = vim.uri_from_fname(profile) }, edits = {} },
        },
    }
    assert(#paths == 1 and paths[1] == profile, vim.inspect(paths))

    vim.fn.writefile({}, profile)
    local b = vim.fn.bufadd(profile)
    vim.fn.bufload(b)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { "<component/>" })
    ext_profiles._save_profiles(paths, { [profile] = true })
    assert(vim.bo[b].modified and vim.fn.readfile(profile)[1] == nil)
    ext_profiles._save_profiles(paths, {})
    assert(not vim.bo[b].modified and vim.fn.readfile(profile)[1] == "<component/>")
    vim.api.nvim_buf_delete(b, { force = true })
end)

local jvm_tests = require "droid.lsp.kotlin.tests"

check("a test's module becomes its Gradle test task", function()
    assert(jvm_tests._task "Deeno.app.debugUnitTest" == "testDebugUnitTest")
    assert(jvm_tests._task "probe.test" == "test")
    assert(jvm_tests._task "probe.shared.jvmTest" == "jvmTest")
    assert(jvm_tests._task "Deeno.app.debugAndroidTest" == nil)
    assert(jvm_tests._task "Deeno.app.androidTest" == nil)

    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. "/core/data/src/test", "p")
    vim.fn.writefile({}, root .. "/core/data/build.gradle.kts")
    local dir, path = jvm_tests._module(root .. "/core/data/src/test/ATest.kt", root)
    assert(dir == root .. "/core/data" and path == ":core:data:", path)
    dir, path = jvm_tests._module(root .. "/src/test/ATest.kt", root)
    assert(dir == root and path == ":", path)
    vim.fn.delete(root, "rf")
end)

check("a Gradle test report becomes counts and quickfix items", function()
    local root = vim.fn.tempname()
    local source = root .. "/src/test/kotlin/demo/CalcTest.kt"
    vim.fn.mkdir(vim.fs.dirname(source), "p")
    vim.fn.writefile({ "package demo" }, source)
    local cases = jvm_tests._parse_report(table.concat({
        '<testsuite name="demo.CalcTest" tests="3">',
        '  <testcase name="adds" classname="demo.CalcTest" time="0.001"/>',
        '  <testcase name="fails on purpose" classname="demo.CalcTest" time="0.002">',
        '    <failure message="expected:&lt;5&gt; but was:&lt;4&gt;&#10;more" type="E">expected:&lt;5&gt;',
        "\tat org.junit.Assert.fail(Assert.java:89)",
        "\tat demo.CalcTest.fails on purpose(CalcTest.kt:15)",
        "</failure>",
        "  </testcase>",
        '  <testcase name="later" classname="demo.CalcTest" time="0.0">',
        "    <skipped/>",
        "  </testcase>",
        '  <system-out><![CDATA[<testcase name="printed" classname="x"/>]]></system-out>',
        "</testsuite>",
    }, "\n"))
    assert(#cases == 3, vim.inspect(cases))
    assert(cases[1].status == "passed" and cases[2].status == "failed" and cases[3].status == "skipped")

    local messages = {}
    local notify = vim.notify
    vim.notify = function(m)
        messages[#messages + 1] = m
    end
    jvm_tests._report(cases, false, root, root .. "/Other.kt")
    local list = vim.fn.getqflist { title = 0, items = 0 }
    assert(list.title == "Test failures" and #list.items == 1, vim.inspect(list))
    assert(list.items[1].lnum == 15, vim.inspect(list))
    assert(vim.api.nvim_buf_get_name(list.items[1].bufnr) == source, vim.inspect(list))
    assert(list.items[1].text == "fails on purpose: expected:<5> but was:<4>", list.items[1].text)
    assert(messages[1]:find("1 failed, 1 passed, 1 skipped", 1, true), messages[1])

    -- A clean rerun empties droid's own list.
    jvm_tests._report({ cases[1] }, true, root, source)
    assert(#vim.fn.getqflist() == 0)
    jvm_tests._report({}, false, root, source)
    vim.notify = notify
    assert(messages[3]:find("did not run", 1, true), messages[3])
    vim.fn.delete(root, "rf")
end)

check("the test at the cursor is the method, else the class, else the first class", function()
    local function at(line, char)
        return { start = { line = line, character = char }, ["end"] = { line = line, character = char + 3 } }
    end
    local function lines(first, last)
        return { start = { line = first, character = 0 }, ["end"] = { line = last, character = 1 } }
    end
    local tests = {
        { id = "ATest", kind = "SUITE", range = at(5, 6) },
        { id = "ATest#one", kind = "TEST", range = at(8, 8) },
        { id = "BTest", kind = "SUITE", range = at(20, 6) },
    }
    local symbols = {
        {
            range = lines(5, 15),
            selectionRange = at(5, 6),
            children = {
                { range = lines(7, 10), selectionRange = at(8, 8) },
                { range = lines(12, 14), selectionRange = at(12, 8) },
            },
        },
        { range = lines(20, 25), selectionRange = at(20, 6) },
    }
    assert(jvm_tests._pick(tests, symbols, 7).id == "ATest#one")
    assert(jvm_tests._pick(tests, symbols, 13).id == "ATest")
    assert(jvm_tests._pick(tests, symbols, 22).id == "BTest")
    assert(jvm_tests._pick(tests, symbols, 0).id == "ATest")
    assert(jvm_tests._pick({}, symbols, 0) == nil)
end)

check("a test run goes to Gradle, and the last one runs again", function()
    local panel = require "droid.buffer"
    local gradle = require "droid.gradle"
    local run_task, find_gradlew, notify = panel.run_task, gradle.find_gradlew, vim.notify
    local commands, messages = {}, {}
    panel.run_task = function(cmd)
        commands[#commands + 1] = cmd
    end
    gradle.find_gradlew = function()
        return { gradlew = { "sh", "/p/gradlew" }, cwd = "/p" }
    end
    vim.notify = function(m)
        messages[#messages + 1] = m
    end

    jvm_tests.run_last()
    assert(messages[1]:find("No test has run", 1, true), messages[1])
    jvm_tests.run_lens {
        arguments = {
            {
                testId = "demo.CalcTest#adds",
                moduleName = "p.test",
                uri = "file:///p/src/test/CalcTest.kt",
                noDebug = true,
            },
        },
    }
    jvm_tests.run_last()
    assert(#commands == 2 and vim.deep_equal(commands[1], commands[2]), vim.inspect(commands))
    local line = table.concat(commands[1], " ")
    assert(line:find("sh /p/gradlew --console=plain -I ", 1, true) == 1, line)
    assert(line:find("droid-tests.init.gradle :test --rerun --tests demo.CalcTest.adds", 1, true), line)
    assert(not line:find("debugPort", 1, true), line)

    jvm_tests.run({ testId = "A", moduleName = "p.debugAndroidTest", uri = "file:///p/A.kt" }, false)
    assert(messages[#messages]:find("device", 1, true), messages[#messages])
    jvm_tests.run({ testId = "A", moduleName = "p.test", uri = "file:///p/A.kt" }, true)
    assert(messages[#messages]:find "nvim%-dap", messages[#messages])
    assert(#commands == 2, vim.inspect(commands))

    local buf = vim.fn.bufadd "/p/Unsaved.kt"
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "x" })
    jvm_tests.run({ testId = "A", moduleName = "p.test", uri = "file:///p/Unsaved.kt" }, false)
    assert(messages[#messages]:find("unsaved", 1, true), messages[#messages])
    vim.api.nvim_buf_delete(buf, { force = true })

    panel.run_task, gradle.find_gradlew, vim.notify = run_task, find_gradlew, notify
end)

check("a report from before the run is skipped, even within the same second", function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local xml = '<testsuite><testcase classname="A" name="a" time="0"/></testsuite>'
    vim.fn.writefile({ xml }, dir .. "/TEST-A.xml")
    vim.uv.fs_utime(dir .. "/TEST-A.xml", 1000.5, 1000.5)
    assert(#jvm_tests._read_reports(dir, { sec = 1000, nsec = 600000000 }) == 0)
    assert(#jvm_tests._read_reports(dir, { sec = 1000, nsec = 400000000 }) == 1)
    vim.fn.delete(dir, "rf")
end)

check("a stopped debug run closes its session and notifies nothing", function()
    local panel = require "droid.buffer"
    local gradle = require "droid.gradle"
    local run_task, find_gradlew, notify, dap = panel.run_task, gradle.find_gradlew, vim.notify, package.loaded.dap
    local messages, closed, other = {}, 0, 0
    local port
    gradle.find_gradlew = function()
        return { gradlew = { "sh", "/p/gradlew" }, cwd = "/p" }
    end
    vim.notify = function(m)
        messages[#messages + 1] = m
    end
    package.loaded.dap = {
        adapters = { [require("droid.lsp.dap").JVM] = true },
        sessions = function()
            return {
                {
                    config = { port = port },
                    close = function()
                        closed = closed + 1
                    end,
                },
                {
                    config = { port = port },
                    closed = true,
                    close = function()
                        other = other + 1
                    end,
                },
                {
                    config = { port = port + 1 },
                    close = function()
                        other = other + 1
                    end,
                },
            }
        end,
    }
    panel.run_task = function(cmd, _, cb)
        port = tonumber(table.concat(cmd, " "):match "debugPort=(%d+)")
        cb(false, 129)
    end
    jvm_tests.run({ testId = "A", moduleName = "p.test", uri = "file:///p/A.kt" }, true)
    panel.run_task, gradle.find_gradlew, vim.notify, package.loaded.dap = run_task, find_gradlew, notify, dap
    assert(closed == 1 and other == 0 and #messages == 0, vim.inspect { closed, other, messages })

    -- A run without debug is silent too.
    panel.run_task, gradle.find_gradlew, vim.notify =
        function(_, _, cb)
            cb(false, 143)
        end, function()
            return { gradlew = { "sh", "/p/gradlew" }, cwd = "/p" }
        end, function(m)
            messages[#messages + 1] = m
        end
    jvm_tests.run({ testId = "A", moduleName = "p.test", uri = "file:///p/A.kt" }, false)
    panel.run_task, gradle.find_gradlew, vim.notify = run_task, find_gradlew, notify
    assert(#messages == 0, vim.inspect(messages))
end)

check(":DroidImports adds the missing imports first, when the server can", function()
    local function commands_with(kinds)
        local sent = {}
        local server = fake_server { codeActionProvider = { codeActionKinds = kinds }, executeCommandProvider = {} }
        local buf = vim.api.nvim_create_buf(true, false)
        vim.api.nvim_set_current_buf(buf)
        vim.bo[buf].filetype = "kotlin"
        local id = vim.lsp.start({
            name = "kotlin_ls",
            cmd = function(dispatchers)
                local rpc = server(dispatchers)
                local request = rpc.request
                rpc.request = function(method, params, callback)
                    if method == "workspace/executeCommand" then
                        table.insert(sent, params.command)
                    end
                    return request(method, params, callback)
                end
                return rpc
            end,
        }, { bufnr = buf })
        vim.wait(2000, function()
            return #vim.lsp.get_clients { bufnr = buf, name = "kotlin_ls" } > 0
        end)
        vim.cmd "DroidImports"
        vim.wait(2000, function()
            return sent[#sent] == "kotlin.organize.imports"
        end)
        vim.lsp.get_client_by_id(id):stop(true)
        vim.wait(2000, function()
            return vim.lsp.get_client_by_id(id) == nil
        end)
        return sent
    end
    require("droid.lsp.commands").setup()
    local sent = commands_with { "source.organizeImports", "source.addMissingImports" }
    assert(vim.deep_equal(sent, { "kotlin.add.missing.imports", "kotlin.organize.imports" }), vim.inspect(sent))
    sent = commands_with { "source.organizeImports" }
    assert(vim.deep_equal(sent, { "kotlin.organize.imports" }), vim.inspect(sent))
end)

check("an expired kotlin-lsp says so once, and other exits do not", function()
    local dir = vim.fn.tempname()
    local launcher = dir .. "/bin/intellij-server"
    vim.fn.mkdir(dir .. "/bin", "p")
    vim.fn.mkdir(dir .. "/lib", "p")
    vim.fn.writefile({ "#!/bin/sh" }, launcher)
    vim.uv.fs_chmod(launcher, tonumber("755", 8))
    local notify, enable, env, said = vim.notify, vim.lsp.enable, vim.env.KOTLIN_LSP_DIR, {}
    vim.notify = function(msg)
        table.insert(said, msg)
    end
    -- Only the exit handler is under test, so no server starts.
    vim.lsp.enable = function() end
    vim.env.KOTLIN_LSP_DIR = dir
    kotlin_lsp.start(config.get())
    local on_exit = vim.lsp.config.kotlin_ls.on_exit
    on_exit(1, 0, 101)
    vim.wait(50)
    assert(#said == 0, vim.inspect(said))
    on_exit(7, 0, 102)
    on_exit(7, 0, 103)
    vim.wait(50)
    vim.notify, vim.lsp.enable, vim.env.KOTLIN_LSP_DIR = notify, enable, env
    assert(#said == 1 and said[1]:find("has expired", 1, true), vim.inspect(said))
    assert(said[1]:find("releases", 1, true) and said[1]:find(":DroidLspRestart", 1, true), said[1])
end)
