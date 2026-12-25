-- Headless checks for droid's device path and Gradle variants. Run from the repo root:
--   nvim --headless -u NONE --cmd "set rtp+=." -l tests/android_spec.lua
-- Fake `adb` and `emulator` scripts stand in for the SDK. Their output is
-- steered through FAKE_* environment variables set before each check.

-- Absolute, because checks chdir into fixture projects.
vim.opt.runtimepath:prepend(vim.fn.getcwd())

local root = vim.fn.tempname()
local sdk = vim.fs.joinpath(root, "sdk")
local adb = vim.fs.joinpath(sdk, "platform-tools", "adb")
local emulator = vim.fs.joinpath(sdk, "emulator", "emulator")

local function write(path, lines, executable)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile(lines, path)
    if executable then
        vim.uv.fs_chmod(path, tonumber("755", 8))
    end
end

write(adb, {
    "#!/bin/sh",
    'case "$*" in',
    '"devices -l") printf "List of devices attached\\n%b\\n" "$FAKE_DEVICES" ;;',
    '*"emu avd name") echo "$FAKE_AVD_NAME"; echo OK ;;',
    '*resolve-activity*) printf "%s\\n" "$FAKE_RESOLVE" ;;',
    '*"getprop sys.boot_completed") sleep "${FAKE_BOOT_SLEEP:-0}"; echo 1 ;;',
    '*"pm list packages") echo package:com.x ;;',
    '*"pidof "*) [ -n "$FAKE_PID" ] && echo "$FAKE_PID" || exit 1 ;;',
    '*" logcat"*) printf "%b\\n" "$FAKE_LOGCAT"; sleep 5 ;;',
    "esac",
}, true)

write(emulator, {
    "#!/bin/sh",
    '[ -n "$FAKE_ENV_LOG" ] && echo "$ANDROID_AVD_HOME" >> "$FAKE_ENV_LOG"',
    'if [ "$1" = "-list-avds" ]; then printf "Medium_Phone\\nMedium_Tablet\\n"; exit 0; fi',
    'touch "$FAKE_STARTED"',
    'echo "FATAL | Running multiple emulators with the same AVD is an experimental feature."',
    "exit 1",
}, true)

local notes = {}
vim.notify = function(msg)
    table.insert(notes, msg)
end

require("droid.config").setup { android_cli = false, android = { android_home = sdk } }
vim.env.FAKE_STARTED = vim.fs.joinpath(root, "started")

local gradle = require "droid.gradle"
local android = require "droid.android"
local actions = require "droid.actions"
local commands = require "droid.commands"

local function check(name, fn)
    fn()
    io.stdout:write("ok  " .. name .. "\n")
end

-- A project with one app module and the given build outputs, keyed by the
-- directory under app/build/outputs/apk/.
local function fixture(dir, outputs)
    write(vim.fs.joinpath(dir, "settings.gradle.kts"), { 'rootProject.name = "x"' })
    write(vim.fs.joinpath(dir, "app", "build.gradle.kts"), {
        'plugins { id("com.android.application") }',
        'android { defaultConfig { applicationId = "com.x" } }',
    })
    for rel, meta in pairs(outputs) do
        local out_dir = vim.fs.joinpath(dir, "app", "build", "outputs", "apk", rel)
        write(vim.fs.joinpath(out_dir, meta.elements[1].outputFile), { "" })
        write(vim.fs.joinpath(out_dir, "output-metadata.json"), { vim.json.encode(meta) })
    end
end

local flavored = vim.fs.joinpath(root, "flavored")
fixture(flavored, {
    ["demo/debug"] = {
        variantName = "demoDebug",
        applicationId = "com.x.demo",
        elements = { { outputFile = "app-demo-debug.apk" } },
    },
})

local unflavored = vim.fs.joinpath(root, "unflavored")
fixture(unflavored, {
    debug = { variantName = "debug", applicationId = "com.x", elements = { { outputFile = "app-debug.apk" } } },
})

check("find_apks_for_variant finds flavored APKs", function()
    local apks = gradle.find_apks_for_variant(flavored, "DemoDebug")
    assert(#apks == 1 and apks[1]:match "/demo/debug/app%-demo%-debug%.apk$", vim.inspect(apks))
end)

check("find_apks_for_variant finds unflavored APKs", function()
    local apks = gradle.find_apks_for_variant(unflavored, "Debug")
    assert(#apks == 1 and apks[1]:match "/debug/app%-debug%.apk$", vim.inspect(apks))
end)

check("find_application_id reads the variant's applicationId", function()
    vim.fn.chdir(flavored)
    gradle.selected_variant = "DemoDebug"
    local id = android.find_application_id()
    assert(id == "com.x.demo", tostring(id))
end)

check("find_main_activity ignores output without an activity", function()
    vim.env.FAKE_RESOLVE = "No activity found"
    local none = android.find_main_activity(adb, "emulator-5554", "com.x")
    assert(none == nil, tostring(none))
    vim.env.FAKE_RESOLVE = "com.x/.Main"
    local main = android.find_main_activity(adb, "emulator-5554", "com.x")
    assert(main == "com.x/.Main", tostring(main))
end)

check("emulator tools run with config.android.android_avd_home", function()
    local log = vim.fs.joinpath(root, "env.log")
    vim.env.FAKE_ENV_LOG = log
    local cfg = require("droid.config").get()
    cfg.android.android_avd_home = "/tmp/droid-avd-test"
    android.get_available_avds(emulator)
    android.start_emulator(emulator, "Medium_Tablet")
    vim.wait(5000, function()
        return vim.uv.fs_stat(log) ~= nil and #vim.fn.readfile(log) >= 2
    end)
    cfg.android.android_avd_home = nil
    vim.env.FAKE_ENV_LOG = nil
    local lines = vim.uv.fs_stat(log) and vim.fn.readfile(log) or {}
    assert(#lines >= 2 and lines[1] == "/tmp/droid-avd-test" and lines[2] == "/tmp/droid-avd-test", vim.inspect(lines))
end)

vim.env.FAKE_DEVICES = "emulator-5554\tdevice product:sdk_gphone model:sdk_gphone transport_id:1"
vim.env.FAKE_AVD_NAME = "Medium_Phone"

-- A Gradle project whose gradlew appends each call to FAKE_GRADLE_LOG,
-- prints FAKE_GRADLE_TASKS for `tasks --group=install`, and for install
-- tasks prints FAKE_INSTALL_OUTPUT and exits FAKE_INSTALL_EXIT.
local function gradle_project(name)
    local dir = vim.fs.joinpath(root, name)
    write(vim.fs.joinpath(dir, "gradlew"), {
        "#!/bin/sh",
        'echo "$*" >> "$FAKE_GRADLE_LOG"',
        'case "$*" in',
        '"tasks --group=install") printf "%b\\n" "$FAKE_GRADLE_TASKS" ;;',
        'install*) printf "%s\\n" "$FAKE_INSTALL_OUTPUT"; exit "${FAKE_INSTALL_EXIT:-0}" ;;',
        "slow) sleep 1 ;;",
        "esac",
    }, true)
    return dir
end

local gradle_log = vim.fs.joinpath(root, "gradle.log")
vim.env.FAKE_GRADLE_LOG = gradle_log

local function gradle_calls()
    return vim.uv.fs_stat(gradle_log) and vim.fn.readfile(gradle_log) or {}
end

local function count(list, value)
    local n = 0
    for _, v in ipairs(list) do
        if v == value then
            n = n + 1
        end
    end
    return n
end

local function notified(text)
    return table.concat(notes, "\n"):find(text, 1, true) ~= nil
end

-- minbar-android's `tasks --group=install` output, as literal \n escapes for printf %b.
local minbar_tasks = table.concat({
    "Install tasks",
    "-------------",
    "installDemoDebug - Installs the Debug build for flavor Demo.",
    "installDemoDebugAndroidTest - Installs the android (on device) tests for the DemoDebug build.",
    "installProdDebug - Installs the Debug build for flavor Prod.",
    "installProdDebugAndroidTest - Installs the android (on device) tests for the ProdDebug build.",
    "uninstallAll - Uninstall all applications.",
    "uninstallDemoDebug - Uninstalls the Debug build for flavor Demo.",
    "uninstallDemoDebugAndroidTest - Uninstalls the android (on device) tests for the DemoDebug build.",
    "uninstallDemoRelease - Uninstalls the Release build for flavor Demo.",
    "uninstallProdDebug - Uninstalls the Debug build for flavor Prod.",
    "uninstallProdDebugAndroidTest - Uninstalls the android (on device) tests for the ProdDebug build.",
    "uninstallProdRelease - Uninstalls the Release build for flavor Prod.",
}, "\\n")

-- vim.ui.select stub: records each call and answers with answers[prompt],
-- which is a value or a function of the items.
local selects = {}
local answers = {}
vim.ui.select = function(items, opts, on_choice)
    table.insert(selects, { prompt = opts.prompt, items = items })
    local answer = answers[opts.prompt]
    if type(answer) == "function" then
        answer = answer(items)
    end
    on_choice(answer)
end

local function pick(kind)
    local result
    gradle.pick_variant(kind, function(ok)
        result = ok
    end)
    vim.wait(5000, function()
        return result ~= nil
    end)
    return result
end

local flavored_gradle = gradle_project "gradle-flavored"
vim.fn.chdir(flavored_gradle)
vim.env.FAKE_GRADLE_TASKS = minbar_tasks

check("pick_variant offers every real variant for a build", function()
    gradle.selected_variant = "Debug"
    selects = {}
    answers["Select build variant:"] = "DemoRelease"
    assert(pick "build" == true)
    assert(
        vim.deep_equal(selects[1].items, { "DemoDebug", "DemoRelease", "ProdDebug", "ProdRelease" }),
        vim.inspect(selects)
    )
    assert(gradle.selected_variant == "DemoRelease", gradle.selected_variant)
end)

check("pick_variant offers only installable variants for an install", function()
    gradle.selected_variant = "Debug"
    selects = {}
    answers["Select build variant:"] = "ProdDebug"
    assert(pick "install" == true)
    assert(vim.deep_equal(selects[1].items, { "DemoDebug", "ProdDebug" }), vim.inspect(selects))
end)

check("pick_variant lists the last pick first", function()
    selects = {}
    answers["Select build variant:"] = "ProdDebug"
    assert(pick "install" == true)
    assert(selects[1].items[1] == "ProdDebug", vim.inspect(selects))
end)

check("pick_variant discovers variants once per project until sync", function()
    local tasks_call = "tasks --group=install"
    assert(count(gradle_calls(), tasks_call) == 1, vim.inspect(gradle_calls()))
    local synced
    gradle.sync(function()
        synced = true
    end)
    vim.wait(5000, function()
        return synced
    end)
    answers["Select build variant:"] = "ProdDebug"
    assert(pick "install" == true)
    assert(count(gradle_calls(), tasks_call) == 2, vim.inspect(gradle_calls()))
end)

check("pick_variant stops when the picker is cancelled", function()
    answers["Select build variant:"] = nil
    assert(pick "build" == false)
end)

check("pick_variant takes a single variant without asking", function()
    vim.fn.chdir(gradle_project "gradle-single")
    vim.env.FAKE_GRADLE_TASKS =
        "installDebug - Installs the Debug build.\\nuninstallDebug - Uninstalls the Debug build."
    gradle.selected_variant = "ProdDebug"
    selects = {}
    assert(pick "install" == true)
    assert(#selects == 0, vim.inspect(selects))
    assert(gradle.selected_variant == "Debug", gradle.selected_variant)
end)

check("pick_variant stops when nothing can be installed", function()
    vim.fn.chdir(gradle_project "gradle-release-only")
    vim.env.FAKE_GRADLE_TASKS = "uninstallRelease - Uninstalls the Release build."
    notes = {}
    assert(pick "install" == false)
    assert(notified "No installable variants found", table.concat(notes, "\n"))
end)

check(":DroidBuild asks for a variant, then builds it", function()
    vim.fn.chdir(flavored_gradle)
    vim.env.FAKE_GRADLE_TASKS = minbar_tasks
    commands.setup_commands()
    assert(vim.fn.exists ":DroidBuildVariant" == 0, ":DroidBuildVariant still exists")
    notes = {}
    answers["Select build variant:"] = "ProdRelease"
    vim.cmd "DroidBuild"
    vim.wait(5000, function()
        return notified "ProdRelease APK built successfully"
    end)
    assert(count(gradle_calls(), "assembleProdRelease") == 1, vim.inspect(gradle_calls()))
end)

check("a failed install shows Gradle's output", function()
    vim.fn.chdir(flavored_gradle)
    gradle.selected_variant = "DemoDebug"
    vim.env.FAKE_INSTALL_OUTPUT = "Ambiguous matches"
    vim.env.FAKE_INSTALL_EXIT = "1"
    local result
    gradle.install(function(success)
        result = { success = success }
    end)
    vim.wait(10000, function()
        return result ~= nil
    end)
    vim.wait(200)
    vim.env.FAKE_INSTALL_OUTPUT = nil
    vim.env.FAKE_INSTALL_EXIT = nil
    assert(result and result.success == false, vim.inspect(result))
    local buf = require("droid.buffer").buffer_id
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    assert(text:find("Ambiguous matches", 1, true), text)
end)

check(":DroidRun asks for a variant, then a running device, then installs it in one Gradle run", function()
    vim.fn.chdir(flavored_gradle)
    vim.env.FAKE_GRADLE_TASKS = minbar_tasks
    commands.setup_commands()
    assert(vim.fn.exists ":DroidInstall" == 0, ":DroidInstall still exists")
    assert(vim.fn.exists ":DroidDevices" == 0, ":DroidDevices still exists")
    assert(vim.fn.exists ":DroidEmulatorCreate" == 0, ":DroidEmulatorCreate still exists")
    assert(vim.fn.exists ":DroidEmulator" == 2, ":DroidEmulator is missing")
    assert(require("droid").install_only == nil, "install_only is still exported")
    -- Two devices, so the device picker shows instead of auto-selecting one.
    vim.env.FAKE_DEVICES = "emulator-5554\tdevice product:sdk_gphone model:sdk_gphone\\nR58M\tdevice model:Pixel"
    gradle.selected_variant = "Debug"
    selects = {}
    answers["Select build variant:"] = "DemoDebug"
    answers["Select device to run on"] = function(items)
        return items[1]
    end
    local before = #gradle_calls()
    vim.cmd "DroidRun"
    vim.wait(10000, function()
        return #gradle_calls() >= before + 1
    end)
    vim.wait(500)
    local calls = vim.list_slice(gradle_calls(), before + 1)
    assert(vim.deep_equal(calls, { "installDemoDebug" }), vim.inspect(calls))
    assert(selects[1] and selects[1].prompt == "Select build variant:", vim.inspect(selects))
    assert(selects[2] and selects[2].prompt == "Select device to run on", vim.inspect(selects))
end)

local buffer = require "droid.buffer"
local logcat = require "droid.logcat"

check("closing the panel leaves a running Gradle task alone", function()
    vim.fn.chdir(flavored_gradle)
    local result
    gradle.task("slow", nil, function(ok)
        result = ok
    end)
    vim.api.nvim_win_close(buffer.window_id, true)
    vim.wait(5000, function()
        return result ~= nil
    end)
    assert(result == true, tostring(result))
end)

check("a gradlew without its executable bit runs through sh and stays as it is", function()
    local dir = gradle_project "gradle-no-exec"
    local gradlew = vim.fs.joinpath(dir, "gradlew")
    vim.uv.fs_chmod(gradlew, tonumber("644", 8))
    vim.fn.chdir(dir)
    local result
    gradle.clean(function(ok)
        result = ok
    end)
    vim.wait(5000, function()
        return result ~= nil
    end)
    assert(result == true, tostring(result))
    assert(vim.fn.executable(gradlew) == 0, "gradlew was chmodded")
end)

check(":DroidLogcatFilter grep= keeps only lines containing the text", function()
    vim.fn.chdir(flavored_gradle)
    vim.env.FAKE_DEVICES = "emulator-5554\tdevice product:x model:x"
    vim.env.FAKE_LOGCAT = "keep[ this\\ndrop this\\nkeep[ that"
    vim.cmd "DroidLogcatFilter package=none grep=keep["
    vim.wait(3000, function()
        return buffer.buffer_type == "logcat" and #vim.api.nvim_buf_get_lines(buffer.buffer_id, 0, -1, false) >= 2
    end)
    local lines = vim.api.nvim_buf_get_lines(buffer.buffer_id, 0, -1, false)
    assert(vim.deep_equal(lines, { "keep[ this", "keep[ that" }), vim.inspect(lines))
    logcat.stop()
end)

check("refreshing logcat with no session says nothing about stopping one", function()
    notes = {}
    logcat.refresh_logcat(adb, "emulator-5554", nil, { package = "none" })
    vim.wait(200)
    assert(not notified "No active logcat process", table.concat(notes, "\n"))
    logcat.stop()
end)

check("logcat follows the app to its new process", function()
    vim.env.FAKE_PID = "100"
    vim.env.FAKE_LOGCAT = "line"
    logcat.start(adb, "emulator-5554", nil, { package = "com.x" })
    vim.wait(1000, function()
        return logcat.is_running()
    end)
    local first = buffer.current_job_id
    vim.env.FAKE_PID = "200"
    vim.wait(5000, function()
        return buffer.current_job_id ~= first
    end)
    assert(buffer.current_job_id ~= first and logcat.is_running(), "logcat did not restart on the new pid")
    vim.env.FAKE_PID = nil
    logcat.stop()
end)

check(":DroidRun with nothing running points to :DroidEmulator and frees the command", function()
    vim.fn.chdir(flavored_gradle)
    vim.env.FAKE_DEVICES = ""
    notes = {}
    selects = {}
    local before = #gradle_calls()
    vim.cmd "DroidRun"
    vim.wait(3000, function()
        return notified ":DroidEmulator"
    end)
    assert(notified "No running device or emulator", table.concat(notes, "\n"))
    assert(#selects == 0 and #gradle_calls() == before, "DroidRun went on without a device")
    notes = {}
    vim.cmd "DroidRun"
    vim.wait(3000, function()
        return notified ":DroidEmulator"
    end)
    assert(not notified "already running", "the command guard was left set")
end)

local stacktrace = require "droid.stacktrace"

check("stack frames resolve to project files by package and file name", function()
    local root = vim.fn.tempname()
    local function write(rel, lines)
        local path = root .. "/" .. rel
        vim.fn.mkdir(vim.fs.dirname(path), "p")
        vim.fn.writefile(lines, path)
        return path
    end
    local by_dir = write("app/src/main/java/com/app/ui/HomeScreen.kt", { "package com.app.ui" })
    write("app/build/generated/com/app/ui/HomeScreen.kt", { "package com.app.ui" })
    local by_pkg = write("core/src/main/kotlin/Repo.kt", { "// header", "package com.app.data" })
    write("other/src/main/kotlin/Repo.kt", { "package com.other" })

    local f =
        stacktrace.parse "11-14 10:00:00.123  4242  4242 E AndroidRuntime: \tat com.app.ui.HomeScreen$onClick$1.invoke(HomeScreen.kt:42)"
    assert(f and f.class == "com.app.ui.HomeScreen$onClick$1" and f.method == "invoke" and f.line == 42, vim.inspect(f))
    assert(stacktrace.resolve(f, root) == by_dir)
    assert(stacktrace.resolve(stacktrace.parse "at com.app.data.Repo.load(Repo.kt:7)", root) == by_pkg)
    assert(stacktrace.resolve(stacktrace.parse "at android.os.Looper.loop(Looper.java:288)", root) == nil)
    assert(stacktrace.parse "at android.os.Looper.loop(Native Method)" == nil)
    vim.fn.delete(root, "rf")
end)

check("the trace around the cursor, or the last one, goes to quickfix in order", function()
    local lines = {
        "I MyApp: started",
        "E AndroidRuntime: FATAL EXCEPTION: main",
        "E AndroidRuntime: java.lang.IllegalStateException: boom",
        "E AndroidRuntime: \tat com.app.Foo.bar(Foo.kt:3)",
        "E AndroidRuntime: Caused by: java.lang.NullPointerException",
        "E AndroidRuntime: \tat android.os.Looper.loop(Looper.java:288)",
        "E AndroidRuntime: \t... 5 more",
        "I MyApp: after",
    }
    local first, last = stacktrace.trace_bounds(lines, 1)
    assert(first == 2 and last == 7, first .. "-" .. last)
    first, last = stacktrace.trace_bounds(lines, 4)
    assert(first == 2 and last == 7)

    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. "/src/com/app", "p")
    vim.fn.writefile({ "package com.app" }, root .. "/src/com/app/Foo.kt")
    local items, resolved = stacktrace.quickfix_items(vim.list_slice(lines, first, last), root)
    assert(resolved == 1 and #items == 6, vim.inspect(items))
    assert(items[3].lnum == 3 and items[3].text == "at com.app.Foo.bar(Foo.kt:3)", vim.inspect(items[3]))
    assert(items[1].valid == 0 and items[1].text == "FATAL EXCEPTION: main")
    vim.fn.delete(root, "rf")
end)

check(":DroidEmulator cold skips the snapshot on both backends", function()
    local args_log = vim.fs.joinpath(root, "args.log")
    local fake = vim.fs.joinpath(root, "cold", "emulator")
    write(fake, { "#!/bin/sh", 'echo "$*" >> "' .. args_log .. '"' }, true)
    local ended = 0
    local function on_exit()
        ended = ended + 1
    end
    android.start_emulator(fake, "P", nil, true, on_exit)
    vim.wait(3000, function()
        return ended == 1
    end)
    android.start_emulator(fake, "P", nil, false, on_exit)
    vim.wait(3000, function()
        return ended == 2
    end)
    local lines = vim.fn.readfile(args_log)
    assert(lines[1]:find("-avd P -no-snapshot-load", 1, true), vim.inspect(lines))
    assert(not lines[2]:find("snapshot", 1, true), vim.inspect(lines))

    local cli = require "droid.backends.android_cli"
    local system, argv = vim.system, cli.argv
    local ran = {}
    cli.argv = function(args)
        return args
    end
    vim.system = function(cmd)
        ran[#ran + 1] = table.concat(cmd, " ")
    end
    cli.start_emulator("P", nil, nil, true)
    cli.start_emulator "P"
    vim.system, cli.argv = system, argv
    assert(ran[1] == "emulator start --cold P" and ran[2] == "emulator start P", vim.inspect(ran))
end)

check("an emulator that does not boot in time is reported, a booted or ended one is not", function()
    local timeout = android.boot_timeout_ms
    android.boot_timeout_ms = 20
    local function watch(devices, cold, cancel)
        notes = {}
        vim.env.FAKE_DEVICES = devices
        vim.env.FAKE_AVD_NAME = "P"
        local stop = android._watch_boot("P", cold)
        if cancel then
            stop()
        end
        vim.wait(1000, function()
            return #notes > 0
        end)
        return table.concat(notes, "\n")
    end
    local booted = "emulator-5554\tdevice model:x"
    assert(watch("emulator-5554\toffline"):find(":DroidEmulator cold", 1, true), vim.inspect(notes))
    local cold = watch("emulator-5554\toffline", true)
    assert(cold:find("has still not booted", 1, true) and not cold:find ":DroidEmulator", cold)
    assert(watch(booted) == "", vim.inspect(notes))
    assert(watch("", false, true) == "", vim.inspect(notes))
    android.boot_timeout_ms = timeout
end)

check("build errors point to the source line, once each", function()
    local build_errors = require "droid.build_errors"
    local project = vim.fs.joinpath(root, "bad project")
    local function path(rel)
        local full = vim.fs.joinpath(project, rel)
        write(full, { "" })
        return full
    end
    local kt, java = path "app/src/main/kotlin/A.kt", path "app/src/main/java/B.java"
    local layout, values = path "app/src/main/res/layout/bad.xml", path "app/src/main/res/values/bad.xml"
    local manifest = path "app/src/main/AndroidManifest.xml"
    local kts, groovy = path "app/build.gradle.kts", path "lib/build.gradle"
    local output = table.concat({
        "\27[1m<==---> 40% EXECUTING [1s]\27[m\27[26De: " .. vim.uri_from_fname(kt) .. ":4:12 Return type mismatch.",
        "w: " .. vim.uri_from_fname(kt) .. ":1:1 unused",
        "e: [ksp] " .. kt .. ":7: No provider",
        java .. ":3: error: cannot find symbol",
        "    Missing y;",
        "  " .. java .. ":3: error: cannot find symbol",
        "ERROR: " .. values .. ":2:25: Resource and asset merger: bad tag",
        "     com.x.app-main-42:/layout/bad.xml:4: error: attribute android:nope not found.",
        "     com.x.app-mergeDebugResources-38:/values/values.xml:298: error: not a source file",
        "   > Resource compilation failed (Failed to compile resource file: "
            .. layout
            .. ": . Cause: javax.xml.stream.XMLStreamException: ParseError at [row,col]:[3,1]",
        '     Message: Element type "View" is open.). Check logs for more details.',
        manifest .. ":12:9-20:20 Error:",
        "\tandroid:exported needs to be explicitly specified",
        "e: " .. vim.uri_from_fname(kts) .. ":85:1: Unresolved reference 'nope'.",
        "* Where:",
        "Build file '" .. kts .. "' line: 85",
        "* What went wrong:",
        "Script compilation error:",
        "* Where:",
        "Build file '" .. groovy .. "' line: 2",
        "* What went wrong:",
        "A problem occurred evaluating project ':lib'.",
        "> Could not get unknown property 'foo'",
        "e: file:///gone/C.kt:1:1 not on disk",
    }, "\r\n\r\n")
    local got = vim.tbl_map(function(i)
        return ("%s:%d:%s %s"):format(vim.fs.basename(i.filename), i.lnum, i.col or "", i.text)
    end, build_errors.parse(output, project))
    local want = {
        "A.kt:4:12 Return type mismatch.",
        "A.kt:7: No provider",
        "B.java:3: cannot find symbol",
        "bad.xml:2:25 Resource and asset merger: bad tag",
        "bad.xml:4: attribute android:nope not found.",
        'bad.xml:3:1 Element type "View" is open.',
        "AndroidManifest.xml:12:9 android:exported needs to be explicitly specified",
        "build.gradle.kts:85:1 Unresolved reference 'nope'.",
        "build.gradle:2: A problem occurred evaluating project ':lib'. > Could not get unknown property 'foo'",
    }
    assert(vim.deep_equal(got, want), vim.inspect(got))
end)

check("a failed run fills quickfix, a stopped one leaves it, a good one empties only droid's list", function()
    local build_errors = require "droid.build_errors"
    local file = vim.fs.joinpath(root, "bad project", "lib", "build.gradle")
    local output = file .. ":1: error: boom"
    vim.fn.setqflist({}, " ", { title = "mine", items = { { text = "keep" } } })
    assert(build_errors.report("", 0, root) == "" and vim.fn.getqflist({ title = 0 }).title == "mine")
    assert(build_errors.report(output, 1, root) == ". 1 build error, :copen lists it")
    assert(#vim.fn.getqflist() == 1 and vim.fn.getqflist({ title = 0 }).title == "Build errors")
    assert(build_errors.report("", 129, root) == "" and #vim.fn.getqflist() == 1)
    assert(build_errors.report("", 0, root) == "" and #vim.fn.getqflist() == 0)
    vim.cmd "silent colder"
    assert(vim.fn.getqflist()[1].text == "keep")
end)

check("the function at the cursor is found with the class it compiles into", function()
    local preview = require "droid.preview"
    local source = {
        "package com.x.ui", -- 1
        "",
        "@Composable",
        "fun Plain() {",
        '    Text("} fun no() {") // }', -- 5
        "}",
        "",
        "/** A { brace. */",
        "@Preview(",
        '    name = "Dark",', -- 10
        ")",
        "@Composable",
        "private fun HomePreview() {",
        "    Home(",
        "        onClick = {},", -- 15
        "    )",
        "}",
        "",
        "@PreviewLightDark @Composable fun Short() =",
        "    Home()", -- 20
        "",
        "class Outer {",
        "    object Inner {",
        "        @Preview",
        "        @Composable", -- 25
        '        fun Deep() { Text("""a "quoted" }""") }',
        "    }",
        "}", -- 28
        "",
        "@Preview",
        "// a { comment",
        "/* another */",
        "@Composable", -- 33
        "fun Commented() {}",
        "",
        "@Preview",
        "@Composable",
        "fun Template() {", -- 38
        '    Text("${f("}")} {")',
        '    Text("""${f("}")} {""")',
        "}",
    }
    local function at(row, name)
        local found = preview._function_at(table.concat(source, "\n"), row, name or "/p/home-screen.kt")
        return found and (found.fqn .. (found.annotated and " preview" or "")) or "none"
    end
    local home = "com.x.ui.Home_screenKt.HomePreview preview"
    assert(at(1) == "none" and at(7) == "none" and at(22) == "none" and at(28) == "none", at(1) .. at(7) .. at(22))
    assert(at(5) == "com.x.ui.Home_screenKt.Plain", at(5))
    for _, row in ipairs { 9, 10, 13, 15, 17 } do
        assert(at(row) == home, row .. " " .. at(row))
    end
    assert(at(20) == "com.x.ui.Home_screenKt.Short preview", at(20))
    assert(at(25) == "com.x.ui.Outer$Inner.Deep preview", at(25))
    for _, row in ipairs { 30, 31, 32 } do
        assert(at(row) == "com.x.ui.Home_screenKt.Commented preview", row .. " " .. at(row))
    end
    for _, row in ipairs { 39, 40, 41 } do
        assert(at(row) == "com.x.ui.Home_screenKt.Template preview", row .. " " .. at(row))
    end
    table.insert(source, 1, '@file:JvmName("Screens")')
    assert(at(14) == "com.x.ui.Screens.HomePreview preview", at(14))
end)

-- A fake `android` logs its arguments and folder, and answers with
-- FAKE_PREVIEW_OUT on stdout, or FAKE_PREVIEW_LIST for `preview list`, and
-- FAKE_PREVIEW_ERR on stderr.
local preview_project = vim.fs.joinpath(root, "preview")
local preview_file = vim.fs.joinpath(preview_project, "app/src/main/kotlin/Home.kt")
write(vim.fs.joinpath(preview_project, "settings.gradle.kts"), { "" })
write(vim.fs.joinpath(preview_project, "app/build.gradle.kts"), { "" })
write(preview_file, { "package com.x", "", "@Preview", "@Composable", "fun HomePreview() {", "}" })
local preview_log = vim.fs.joinpath(root, "preview.log")
local fake_android = vim.fs.joinpath(root, "preview-bin", "android")
write(fake_android, {
    "#!/bin/sh",
    'echo "$PWD $*" >> "' .. preview_log .. '"',
    '[ -n "$FAKE_PREVIEW_SLEEP" ] && sleep "$FAKE_PREVIEW_SLEEP"',
    'printf "%s" "$FAKE_PREVIEW_ERR" >&2',
    'case "$*" in',
    '"preview list"*) if [ -n "$FAKE_PREVIEW_LIST" ]; then printf "%s" "$FAKE_PREVIEW_LIST"; exit 0; fi ;;',
    '*@demoDebug) printf "%s" "$FAKE_PREVIEW_OK"; exit 0 ;;',
    "esac",
    'printf "%s" "$FAKE_PREVIEW_OUT"; exit "${FAKE_PREVIEW_EXIT:-0}"',
}, true)

-- Runs :DroidPreview on the fixture and waits for `count` notifications or
-- opened pictures after the first one, which says what it is doing.
local function run_preview(env, count, row, file, command)
    local cli = require "droid.backends.android_cli"
    local argv, available, ui_open = cli.argv, cli.is_available, vim.ui.open
    cli.argv = function(args)
        return vim.list_extend({ fake_android }, args)
    end
    cli.is_available = function()
        return true
    end
    local opened = {}
    vim.ui.open = function(path)
        table.insert(opened, path)
    end
    for _, key in ipairs { "OUT", "LIST", "ERR", "OK", "EXIT", "SLEEP" } do
        vim.env["FAKE_PREVIEW_" .. key] = env[key]
    end
    notes, selects = {}, {}
    vim.fn.delete(preview_log)
    vim.cmd.edit(file or preview_file)
    vim.api.nvim_win_set_cursor(0, { row or 5, 0 })
    vim.cmd(command or "DroidPreview")
    vim.wait(5000, function()
        return #opened + #notes - 1 >= count
    end)
    cli.argv, cli.is_available, vim.ui.open = argv, available, ui_open
    return opened, vim.uv.fs_stat(preview_log) and vim.fn.readfile(preview_log) or {}
end

local function rendered(...)
    local results = vim.tbl_map(function(path)
        return { imagePath = path }
    end, { ... })
    return vim.json.encode { success = true, results = results }
end

check(":DroidPreview renders the function at the cursor in its module and opens the picture", function()
    local opened, calls = run_preview({ OUT = "A new version is available\n" .. rendered "/out/HomePreview_0.png" }, 1)
    assert(vim.deep_equal(opened, { "/out/HomePreview_0.png" }), vim.inspect { opened, notes })
    assert(#calls == 1 and vim.startswith(calls[1], vim.uv.fs_realpath(preview_project) .. "/app "), vim.inspect(calls))
    assert(calls[1]:find("preview render ", 1, true), calls[1])
    assert(calls[1]:find("--fqn=com.x.HomeKt.HomePreview ", 1, true), calls[1])

    answers["Select preview to open:"] = "/out/HomePreview_Big_f428f5e1_0.png"
    opened = run_preview({ OUT = rendered("/out/HomePreview_Light_0.png", "/out/HomePreview_Big_f428f5e1_0.png") }, 1)
    assert(vim.deep_equal(opened, { "/out/HomePreview_Big_f428f5e1_0.png" }), vim.inspect { opened, notes })
end)

-- A PNG header is all the preview reads: 400x200 pixels.
local wide_png = vim.fs.joinpath(root, "Wide_0.png")
do
    local fd = assert(io.open(wide_png, "wb"))
    fd:write "\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\1\144\0\0\0\200"
    fd:close()
end

-- Stands in for vim.ui.img in a terminal that draws pictures, and records
-- what it is asked to do.
local function fake_img()
    local calls = {}
    vim.ui.img = {
        _supported = function()
            return true
        end,
        set = function(data, opts)
            table.insert(calls, { "set", type(data) == "string" and #data or data, opts })
            return 7
        end,
        del = function(id)
            table.insert(calls, { "del", id })
        end,
    }
    return calls
end

check(":DroidPreview draws the picture in a float when the terminal can", function()
    local real, config = vim.ui.img, require("droid.config").get().preview
    local calls = fake_img()
    config.layout = "float"
    local opened = run_preview({ OUT = rendered(wide_png) }, 0)
    vim.wait(5000, function()
        return #calls > 0
    end)
    local win = vim.api.nvim_get_current_win()
    local float = vim.api.nvim_win_get_config(win)
    local placed = calls[1] and calls[1][3] or {}
    local pos = vim.fn.win_screenpos(win)
    assert(#opened == 0 and float.relative == "editor", vim.inspect { opened, notes, float })
    assert(vim.inspect(float.title):find("Wide_0", 1, true), vim.inspect(float.title))
    assert(placed.row == pos[1] + 1 and placed.col == pos[2] + 1, vim.inspect { placed, pos })
    assert(placed.width == float.width and placed.height == float.height, vim.inspect { placed, float })
    -- A 2:1 picture in cells twice as tall as wide is four times as wide.
    assert(math.abs(placed.width - 4 * placed.height) <= 2, vim.inspect(placed))
    vim.api.nvim_feedkeys("q", "x", false)
    assert(not vim.api.nvim_win_is_valid(win), "float still open")
    assert(vim.deep_equal(calls[2], { "del", 7 }), vim.inspect(calls))
    config.layout = "split"

    config.in_editor = false
    calls = fake_img()
    opened = run_preview({ OUT = rendered(wide_png) }, 1)
    config.in_editor = true
    vim.ui.img = real
    assert(vim.deep_equal(opened, { wide_png }) and #calls == 0, vim.inspect { opened, calls })
end)

-- The text in the preview pane, without the spaces that center it.
local function pane_text(win)
    local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false)
    return vim.trim(table.concat(vim.tbl_map(vim.trim, lines), " "))
end

check(":DroidPreview opens a pane on the right that shows the render, then renders again on save", function()
    local real, cli = vim.ui.img, require "droid.backends.android_cli"
    local calls = fake_img()
    vim.cmd.only()
    -- The pane opens before the render ends and says it is rendering.
    local opened = run_preview({ OUT = rendered(wide_png), SLEEP = "1" }, -1)
    local code = vim.api.nvim_get_current_win()
    local wins = vim.api.nvim_tabpage_list_wins(0)
    local pane = wins[#wins]
    local info, code_info = vim.fn.getwininfo(pane)[1], vim.fn.getwininfo(code)[1]
    assert(#wins == 2 and pane ~= code, vim.inspect { notes, wins })
    assert(vim.api.nvim_buf_get_name(0) == preview_file, "the cursor left the code")
    assert(info.wincol > code_info.wincol, "the preview is not on the right")
    assert(pane_text(pane):find("Rendering building :app...", 1, true), pane_text(pane))
    assert(#calls == 0, vim.inspect(calls))
    local first = pane_text(pane)
    vim.wait(250)
    assert(pane_text(pane) ~= first and pane_text(pane):find("Rendering", 1, true), "the spinner did not turn")

    vim.wait(5000, function()
        return #calls > 0
    end)
    info = vim.fn.getwininfo(pane)[1]
    local placed = calls[1] and calls[1][3] or {}
    assert(#opened == 0 and pane_text(pane) == "", vim.inspect { opened, notes, pane_text(pane) })
    assert(vim.wo[pane].winbar:find("Wide_0", 1, true), vim.wo[pane].winbar)
    assert(placed.row == info.winrow + info.winbar, vim.inspect { placed, info })
    assert(placed.col >= info.wincol and placed.col + placed.width <= info.wincol + info.width, vim.inspect(placed))
    assert(math.abs(placed.width - 4 * placed.height) <= 2, vim.inspect(placed))

    -- Headless Neovim has no screen to fire WinResized, so the test does.
    vim.api.nvim_win_set_width(pane, 30)
    -- Resizing a window only moves the picture. Resizing Neovim sends it
    -- again in full once the screen settles, as the terminal dropped it.
    vim.api.nvim_exec_autocmds("WinResized", {})
    vim.api.nvim_exec_autocmds("WinResized", {})
    info = vim.fn.getwininfo(pane)[1]
    local moved = calls[2] and calls[2][3] or {}
    assert(#calls == 2 and calls[2][2] == 7, vim.inspect(calls))
    assert(
        moved.width <= 30 and moved.col == info.wincol + math.floor((30 - moved.width) / 2),
        vim.inspect { moved, info }
    )
    for _ = 1, 3 do
        vim.api.nvim_exec_autocmds("VimResized", {})
    end
    vim.wait(1000, function()
        return #calls >= 4
    end)
    vim.wait(300)
    assert(#calls == 4 and vim.deep_equal(calls[3], { "del", 7 }) and calls[4][2] == 24, vim.inspect(calls))
    assert(vim.deep_equal(calls[4][3], moved), vim.inspect(calls))

    -- Saving a file of the module renders the same preview again. The old
    -- picture stays until the new one is ready.
    local argv, available = cli.argv, cli.is_available
    cli.argv = function(args)
        return vim.list_extend({ fake_android }, args)
    end
    cli.is_available = function()
        return true
    end
    vim.fn.delete(preview_log)
    calls = fake_img()
    vim.cmd "silent write"
    local function deleted()
        return vim.iter(calls):any(function(call)
            return call[1] == "del"
        end)
    end
    assert(vim.wo[pane].winbar:find("rendering", 1, true) and not deleted(), vim.inspect { vim.wo[pane].winbar, calls })
    vim.wait(5000, deleted)
    vim.wait(1000, function()
        return calls[#calls][1] == "set"
    end)
    local log = vim.uv.fs_stat(preview_log) and vim.fn.readfile(preview_log) or {}
    assert(#log == 1 and log[1]:find("--fqn=com.x.HomeKt.HomePreview ", 1, true), vim.inspect(log))
    assert(calls[#calls][1] == "set" and calls[#calls][2] == 24, vim.inspect(calls))
    assert(not vim.wo[pane].winbar:find("rendering", 1, true), vim.wo[pane].winbar)
    assert(vim.api.nvim_win_is_valid(pane) and #vim.api.nvim_tabpage_list_wins(0) == 2, "a second pane opened")

    -- A failed build replaces the picture with the reason.
    vim.env.FAKE_PREVIEW_OUT = vim.json.encode { success = false, globalError = "exit code 1", results = {} }
    vim.env.FAKE_PREVIEW_ERR, vim.env.FAKE_PREVIEW_EXIT = "* What went wrong:\n> No space left", "1"
    vim.env.FAKE_PREVIEW_SLEEP = nil
    vim.cmd "silent write"
    vim.wait(5000, function()
        return pane_text(pane) ~= ""
    end)
    assert(pane_text(pane):find("Build failed", 1, true), pane_text(pane))
    assert(pane_text(pane):find("No space left", 1, true), pane_text(pane))
    assert(vim.deep_equal(calls[#calls], { "del", 7 }), vim.inspect(calls))
    vim.env.FAKE_PREVIEW_ERR, vim.env.FAKE_PREVIEW_EXIT = nil, nil

    -- Closing the pane stops the renders.
    vim.api.nvim_win_close(pane, true)
    vim.fn.delete(preview_log)
    vim.cmd "silent write"
    vim.wait(300)
    cli.argv, cli.is_available, vim.ui.img = argv, available, real
    assert(not vim.uv.fs_stat(preview_log), "rendered after the pane closed")
end)

check(":DroidPreviewHide and :DroidPreviewShow bring the preview back without rendering", function()
    local real, config = vim.ui.img, require("droid.config").get().preview
    local calls = fake_img()
    local function wins()
        return vim.api.nvim_tabpage_list_wins(0)
    end
    vim.cmd.only()
    run_preview({ OUT = rendered(wide_png) }, 0)
    vim.wait(5000, function()
        return #calls > 0
    end)
    vim.cmd "DroidPreviewHide"
    assert(#wins() == 1 and vim.deep_equal(calls[#calls], { "del", 7 }), vim.inspect(calls))
    vim.cmd "DroidPreviewHide"

    vim.fn.delete(preview_log)
    vim.cmd "silent write"
    local code = vim.api.nvim_get_current_win()
    vim.cmd "DroidPreviewShow"
    vim.cmd "DroidPreviewShow"
    assert(#wins() == 2 and vim.api.nvim_get_current_win() == code, vim.inspect(wins()))
    assert(calls[#calls][1] == "set" and calls[#calls][2] == 24, vim.inspect(calls))
    assert(vim.wo[wins()[2]].winbar:find("Wide_0", 1, true), vim.wo[wins()[2]].winbar)
    -- q hides it as well, and another tab can show it.
    vim.api.nvim_set_current_win(wins()[2])
    vim.api.nvim_feedkeys("q", "x", false)
    vim.cmd "tabnew"
    vim.cmd "DroidPreviewShow"
    assert(#wins() == 2, "not shown in the new tab")
    vim.cmd "tabclose"
    vim.cmd "DroidPreviewToggle"
    assert(#wins() == 2, "the toggle did not show it")
    vim.cmd "DroidPreviewToggle"
    assert(#wins() == 1, "the toggle did not hide it")
    vim.wait(300)
    assert(not vim.uv.fs_stat(preview_log), "hiding and showing rendered")

    -- Hidden while it renders: the picture waits for :DroidPreviewShow.
    calls = fake_img()
    local opened = run_preview({ OUT = rendered(wide_png), SLEEP = "1" }, -1)
    vim.cmd "DroidPreviewHide"
    local ui_open = vim.ui.open
    vim.ui.open = function(path)
        table.insert(opened, path)
    end
    vim.wait(1500)
    assert(#calls == 0 and #opened == 0 and #wins() == 1, vim.inspect { calls, opened })
    vim.cmd "DroidPreviewShow"
    vim.ui.open = ui_open
    assert(#calls == 1 and calls[1][1] == "set" and pane_text(wins()[2]) == "", vim.inspect(calls))
    vim.cmd "DroidPreviewHide"

    config.layout = "float"
    calls = fake_img()
    run_preview({ OUT = rendered(wide_png) }, 0)
    vim.wait(5000, function()
        return #calls > 0
    end)
    vim.cmd "DroidPreviewHide"
    assert(#wins() == 1 and calls[#calls][1] == "del", vim.inspect(calls))
    vim.cmd "DroidPreviewShow"
    assert(vim.api.nvim_win_get_config(0).relative == "editor" and calls[#calls][1] == "set", vim.inspect(calls))
    vim.cmd "DroidPreviewToggle"
    assert(#wins() == 1, "the toggle did not close the float")
    config.layout, vim.ui.img = "split", real
end)

check("a function's previews get names that tell them apart", function()
    local target = { name = "Home", fqn = "com.x.HomeKt.Home", file = "/p/Home.kt" }
    local function names(annotations, ...)
        local source = "package com.x\n\n" .. annotations .. "\n@Composable\nfun Home() {}\n"
        local images = vim.tbl_map(function(name)
            return "/out/" .. name .. ".png"
        end, { ... })
        return table.concat(require("droid.preview")._tab_names(images, target, source), "|")
    end
    local night = "@Preview(uiMode = AndroidUiModes.UI_MODE_NIGHT_YES)\n@Preview"
    assert(names(night, "Home_0", "Home_5903a644_0") == "Default|Night")
    assert(names('@Preview\n@Preview(locale = "id")', "Home_0", "Home_37fe2e01_0") == 'Default|locale = "id"')
    assert(names("@PreviewLightDark", "Home_Dark_d19fbf1f_0", "Home_Light_b29dc7a7_0") == "Dark|Light")
    local several = '@Preview(uiMode = 32)\n@Preview(fontScale = 2f)\n@Preview(name = "Big phone")'
    local got = names(several, "Home_39fcf3fa_0", "Home_5903a644_0", "Home_Big phone_09618bc4_0")
    assert(got == "Variant 1|Variant 2|Big phone", got)
    -- A parameter provider gives several pictures per preview.
    got = names("@Preview", "Home_83938631_0", "Home_83938631_1")
    assert(got == "Default 1|Default 2", got)
    got = names(night, "Home_5903a644_83938631_0", "Home_5903a644_83938631_1", "Home_83938631_0", "Home_83938631_1")
    assert(got == "Night 1|Night 2|Default 1|Default 2", got)
end)

check("several previews show as tabs, behind any text", function()
    local real, config = vim.ui.img, require("droid.config").get().preview
    local calls = fake_img()
    local function picture(name)
        local path = vim.fs.joinpath(root, name)
        assert(vim.uv.fs_copyfile(wide_png, path))
        return path
    end
    local images = { picture "HomePreview_0.png", picture "HomePreview_Big_f428f5e1_0.png" }
    local function sets()
        return #vim.tbl_filter(function(call)
            return call[1] == "set"
        end, calls)
    end
    vim.cmd.only()
    run_preview({ OUT = rendered(unpack(images)) }, 0)
    vim.wait(5000, function()
        return sets() == 1
    end)
    local code, wins = vim.api.nvim_get_current_win(), vim.api.nvim_tabpage_list_wins(0)
    local function shown()
        return vim.wo[wins[2]].winbar:match "TabLineSel# (.-) %%X"
    end
    assert(#selects == 0 and shown() == "Default", vim.inspect { selects, vim.wo[wins[2]].winbar })
    assert(calls[1][3].zindex < 0, vim.inspect(calls))
    vim.cmd "DroidPreviewNext"
    assert(shown() == "Big" and sets() == 2 and vim.api.nvim_get_current_win() == code, vim.wo[wins[2]].winbar)

    -- Rendering again stays on the tab.
    run_preview({ OUT = rendered(unpack(images)) }, 0)
    vim.wait(5000, function()
        return sets() == 3
    end)
    assert(sets() == 3 and shown() == "Big", vim.wo[wins[2]].winbar)
    vim.cmd "DroidPreviewNext"
    assert(shown() == "Default", "it does not go around")
    vim.cmd "DroidPreviewPrev"
    assert(shown() == "Big", vim.wo[wins[2]].winbar)
    vim.api.nvim_set_current_win(wins[2])
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "xt", false)
    assert(shown() == "Default", "<Tab> did nothing")
    require("droid.preview")._click(2)
    assert(shown() == "Big", "the click did nothing")
    -- Hiding and showing stays on the tab too.
    vim.cmd "DroidPreviewHide"
    vim.cmd "DroidPreviewShow"
    wins = vim.api.nvim_tabpage_list_wins(0)
    assert(shown() == "Big", vim.wo[wins[2]].winbar)
    vim.cmd "DroidPreviewHide"

    -- With a background of its own, Neovim would cover a picture further back.
    local normal = vim.api.nvim_get_hl(0, { name = "Normal" })
    local colors = vim.o.termguicolors
    vim.o.termguicolors = true
    vim.api.nvim_set_hl(0, "Normal", { bg = "#101010" })
    vim.cmd "DroidPreviewShow"
    assert(calls[#calls][3].zindex == -1, vim.inspect(calls[#calls]))
    vim.api.nvim_set_hl(0, "Normal", { fg = "#ffffff" })
    vim.api.nvim_exec_autocmds("ColorScheme", {})
    assert(calls[#calls][3].zindex < -1073741824, vim.inspect(calls[#calls]))
    vim.api.nvim_set_hl(0, "Normal", normal)
    vim.o.termguicolors = colors
    vim.cmd "DroidPreviewHide"

    config.layout = "float"
    calls = fake_img()
    run_preview({ OUT = rendered(unpack(images)) }, 0)
    vim.wait(5000, function()
        return sets() == 1
    end)
    local function title()
        return vim.inspect(vim.api.nvim_win_get_config(0).title)
    end
    assert(title():find("Default (1/2)", 1, true), title())
    vim.api.nvim_feedkeys(vim.keycode "<Tab>", "xt", false)
    assert(title():find("Big (2/2)", 1, true), title())
    vim.cmd "DroidPreviewHide"
    vim.cmd "DroidPreviewShow"
    assert(title():find("Big (2/2)", 1, true), title())
    vim.cmd "DroidPreviewHide"
    config.layout, vim.ui.img = "split", real
end)

check(":DroidPreview says why there is no picture", function()
    local issue = {
        severity = "ERROR",
        message = "boom",
        stackTrace = "java.lang.Error: boom\n\tat com.x.HomeKt.A(Home.kt:5)\n",
    }
    -- The daemon adds a blank picture to a crash.
    local crash = { success = false, results = { { imagePath = "/out/HomePreview_0.png", issues = { issue } } } }
    local opened = run_preview({ OUT = vim.json.encode(crash), EXIT = "1" }, 1)
    assert(#opened == 0 and notified "java.lang.Error: boom at com.x.HomeKt.A(Home.kt:5)", vim.inspect(notes))

    -- stderr is cut short, so the errors come from the log it names.
    local log = vim.fs.joinpath(root, "build.log")
    local uri = vim.uri_from_fname(preview_file)
    write(log, { "e: " .. uri .. ":5:1 first", "e: " .. uri .. ":6:1 second" })
    local failed = vim.json.encode { success = false, globalError = "exit code 1", results = {} }
    run_preview({ OUT = failed, ERR = "Build log: " .. log .. "\ne: " .. uri .. ":5:1 first", EXIT = "1" }, 1)
    assert(notified "2 build errors" and #vim.fn.getqflist() == 2, vim.inspect(notes))

    run_preview({ OUT = failed, ERR = "* What went wrong:\n> No space left", EXIT = "1" }, 1)
    assert(notified "the build failed: No space left", vim.inspect(notes))

    run_preview({ ERR = "'preview' is not a valid command", EXIT = "2" }, 1)
    assert(notified "not a valid command" and notified "android update", vim.inspect(notes))
end)

check(":DroidPreviewList lists the module's previews wherever the cursor is", function()
    local listed = vim.json.encode {
        success = true,
        previews = {
            { methodFqn = "com.x.HomeKt.HomePreview", name = "Big" },
            { methodFqn = "com.x.HomeKt.HomePreview", name = "Light" },
            { methodFqn = "com.x.Outer$Inner.Deep" },
        },
    }
    local env = { LIST = "A new version is available\n" .. listed, OUT = rendered "/out/Deep_0.png" }
    answers["Select preview to render:"] = "com.x.Outer$Inner.Deep"
    local script = vim.fs.joinpath(preview_project, "app/build.gradle.kts")
    for _, file in ipairs { preview_file, script } do
        local opened, calls = run_preview(env, 2, 1, file, "DroidPreviewList")
        assert(vim.deep_equal(opened, { "/out/Deep_0.png" }), vim.inspect { opened, notes })
        assert(vim.deep_equal(selects[1].items, { "com.x.HomeKt.HomePreview", "com.x.Outer$Inner.Deep" }))
        assert(#calls == 2 and calls[1]:find("/app preview list ", 1, true), vim.inspect(calls))
        assert(calls[2]:find("--fqn=com.x.Outer$Inner.Deep ", 1, true), calls[2])
    end

    -- An annotated function that turns out not to be a preview.
    local issue = { severity = "ERROR", message = "No @Preview annotations found on method 'com.x.HomeKt.HomePreview'" }
    answers["Select preview to render:"] = nil
    env.OUT = vim.json.encode { success = false, results = { { issues = { issue } } } }
    run_preview(env, 1)
    vim.wait(5000, function()
        return #selects > 0
    end)
    assert(#selects == 1 and #vim.fn.readfile(preview_log) == 2 and not notified "failed", vim.inspect(notes))

    local _, empty =
        run_preview({ LIST = vim.json.encode { success = true, previews = {} } }, 1, 5, nil, "DroidPreviewList")
    assert(#empty == 1 and #selects == 0 and notified "No @Preview functions in app", vim.inspect(notes))
end)

check(":DroidPreview away from a preview renders the last one of the project", function()
    local env = { OUT = rendered "/out/HomePreview_0.png", LIST = vim.json.encode { success = true, previews = {} } }
    run_preview(env, 1)
    local opened, calls = run_preview(env, 1, 1)
    assert(#opened == 1 and #selects == 0, vim.inspect { opened, notes, selects })
    assert(#calls == 1 and calls[1]:find("--fqn=com.x.HomeKt.HomePreview ", 1, true), vim.inspect(calls))

    -- Another Gradle project has its own previews.
    local other = vim.fs.joinpath(root, "other")
    write(vim.fs.joinpath(other, "settings.gradle.kts"), { "" })
    write(vim.fs.joinpath(other, "app/build.gradle.kts"), { "" })
    local other_file = vim.fs.joinpath(other, "app/src/main/kotlin/Other.kt")
    write(other_file, { "package com.y", "", "fun other() {}" })
    _, calls = run_preview(env, 1, 1, other_file)
    assert(#calls == 1 and calls[1]:find("/app preview list ", 1, true), vim.inspect(calls))
end)

check(":DroidPreview asks for a variant when there is no debug one, then remembers it", function()
    local env = {
        OUT = vim.json.encode { success = false, globalError = "exit code 1", results = {} },
        ERR = "> Variant 'debug' does not exist. Available variants: demoDebug, demoRelease, prodDebug, prodRelease",
        OK = rendered "/out/HomePreview_0.png",
        EXIT = "1",
    }
    answers["Select variant to preview:"] = "demoDebug"
    local opened, calls = run_preview(env, 2)
    assert(#opened == 1 and #calls == 2 and vim.endswith(calls[2], " @demoDebug"), vim.inspect { calls, notes })
    assert(vim.deep_equal(selects[1].items, { "demoDebug", "prodDebug" }), vim.inspect(selects))
    opened, calls = run_preview(env, 1)
    assert(#opened == 1 and #calls == 1 and #selects == 0, vim.inspect { calls, selects })
end)

check(":DroidPreview does not build without a saved file in a module", function()
    local cli = require "droid.backends.android_cli"
    local available = cli.is_available
    cli.is_available = function()
        return true
    end
    vim.fn.delete(preview_log)
    vim.cmd.edit(preview_file)
    notes = {}
    vim.api.nvim_buf_set_lines(0, -1, -1, false, { "// edit" })
    vim.cmd "DroidPreview"
    assert(notified "Save the file first", vim.inspect(notes))
    vim.cmd "edit!"
    vim.cmd "enew"
    vim.cmd "DroidPreview"
    assert(notified "Open a file of the module", vim.inspect(notes))
    vim.cmd.edit(vim.fs.joinpath(preview_project, "settings.gradle.kts"))
    vim.cmd "DroidPreview"
    assert(notified "No build.gradle(.kts) found", vim.inspect(notes))
    cli.is_available = available
    vim.cmd "DroidPreview"
    assert(notified "DroidPreview requires android-cli", vim.inspect(notes))
    assert(not vim.uv.fs_stat(preview_log), "android-cli ran")
end)

-- A Gradle project of several modules, and fake `zenity` and `java` commands:
-- the dialog answers with $FAKE_IMAGE, the converter with $FAKE_XML.
local image_project = vim.fs.normalize(vim.fs.joinpath(root, "images"))
local pictures = vim.fs.joinpath(root, "pictures")
local fake_bin = vim.fs.joinpath(root, "image-bin")
write(vim.fs.joinpath(image_project, "settings.gradle.kts"), { "" })
write(vim.fs.joinpath(image_project, "build.gradle.kts"), { "" })
write(vim.fs.joinpath(image_project, "app/build.gradle.kts"), { "" })
write(vim.fs.joinpath(image_project, "core/ui/build.gradle"), { "" })
write(vim.fs.joinpath(image_project, "core/ui/src/androidMain/kotlin/A.kt"), { "" })
write(vim.fs.joinpath(image_project, "buildSrc/build.gradle.kts"), { "" })
write(vim.fs.joinpath(image_project, "build-logic/settings.gradle.kts"), { "" })
write(vim.fs.joinpath(image_project, "build-logic/convention/build.gradle.kts"), { "" })
write(
    vim.fs.joinpath(fake_bin, "zenity"),
    { "#!/bin/sh", '[ -n "$FAKE_IMAGE" ] && echo "$FAKE_IMAGE" || exit 1' },
    true
)
write(vim.fs.joinpath(fake_bin, "bin", "java"), {
    "#!/bin/sh",
    'printf "%s" "$FAKE_WARNING" >&2',
    '[ -n "$FAKE_XML" ] && printf "%s" "$FAKE_XML" || exit 1',
}, true)

--- Run :DroidImagePicker on a picture until it has notified or, when nothing
--- is to be said, for a moment.
---@param paths? string[] pick these files at once instead of `name`
local function pick_image(name, module, content, paths)
    local picture = name and vim.fs.joinpath(pictures, name) or nil
    if picture then
        write(picture, { content or name })
    end
    answers["Select module for the image:"] = function(items)
        return vim.iter(items):find(function(item)
            return item.path == module
        end)
    end
    local saved = { path = vim.env.PATH, display = vim.env.DISPLAY, java = vim.env.JAVA_HOME }
    vim.env.PATH, vim.env.DISPLAY = fake_bin .. ":" .. saved.path, ":0"
    vim.env.JAVA_HOME, vim.env.FAKE_IMAGE = fake_bin, paths and table.concat(paths, "\n") or picture
    vim.cmd "enew"
    vim.cmd.cd(image_project)
    notes, selects = {}, {}
    vim.cmd "DroidImagePicker"
    vim.wait((picture or paths) and 3000 or 200, function()
        return #notes > (paths and 1 or 0)
    end, 10)
    vim.env.PATH, vim.env.DISPLAY, vim.env.JAVA_HOME = saved.path, saved.display, saved.java
end

local function saved_image(rel)
    local path = vim.fs.joinpath(image_project, rel)
    return vim.uv.fs_stat(path) and table.concat(vim.fn.readfile(path), "\n") or nil
end

check(":DroidImagePicker saves an image in the picked module's res/drawable", function()
    answers["How to add this image?"] = "Put as is (res/drawable)"
    pick_image("My Icon-2.PNG", ":app")
    assert(saved_image "app/src/main/res/drawable/my_icon_2.png" == "My Icon-2.PNG", vim.inspect(notes))
    local paths = vim.tbl_map(function(item)
        return item.path
    end, selects[2].items)
    assert(vim.deep_equal(paths, { ":app", ":core:ui" }), vim.inspect(paths))
    pick_image("button.9.png", ":core:ui")
    assert(saved_image "core/ui/src/androidMain/res/drawable/button.9.png", vim.inspect(notes))
end)

check(":DroidImagePicker asks for another name instead of overwriting", function()
    local input, prompts = vim.ui.input, {}
    vim.ui.input = function(opts, on_answer)
        table.insert(prompts, opts.default)
        on_answer(opts.default)
    end
    pick_image("My_Icon_2.webp", ":app")
    vim.ui.input = input
    assert(vim.deep_equal(prompts, { "my_icon_2_2" }), vim.inspect(prompts))
    assert(saved_image "app/src/main/res/drawable/my_icon_2.png" == "My Icon-2.PNG")
    assert(saved_image "app/src/main/res/drawable/my_icon_2_2.webp", vim.inspect(notes))
end)

check(":DroidImagePicker converts an SVG, or keeps it in res/raw", function()
    local jar = vim.fs.joinpath(sdk, "cmdline-tools", "latest", "lib", "lint-classpath.jar")
    answers["Convert this SVG?"] = "Convert to vector XML (res/drawable)"
    vim.env.FAKE_XML = "<vector/>"
    pick_image("logo.svg", ":app")
    assert(notified "cmdline-tools/latest" and not saved_image "app/src/main/res/drawable/logo.xml", vim.inspect(notes))

    write(jar, { "" })
    pick_image("logo.svg", ":app")
    assert(saved_image "app/src/main/res/drawable/logo.xml" == "<vector/>", vim.inspect(notes))
    vim.env.FAKE_WARNING = "ERROR @ line 1: <filter> is not supported"
    pick_image("glow.svg", ":app")
    assert(
        saved_image "app/src/main/res/drawable/glow.xml" and notified "<filter> is not supported",
        vim.inspect(notes)
    )

    vim.env.FAKE_XML = nil
    pick_image("broken.svg", ":app")
    assert(notified "SVG not converted" and not saved_image "app/src/main/res/drawable/broken.xml", vim.inspect(notes))
    vim.env.FAKE_WARNING = nil

    answers["Convert this SVG?"] = "Keep as SVG (res/raw)"
    pick_image("logo.svg", ":app")
    assert(saved_image "app/src/main/res/raw/logo.svg" == "logo.svg", vim.inspect(notes))
end)

check(":DroidImagePicker refuses what Android cannot draw, and does nothing on cancel", function()
    pick_image("photo.heic", ":app")
    assert(notified "no drawable of type .heic" and #selects == 0, vim.inspect(notes))
    pick_image(nil, ":app")
    assert(#notes == 0 and #selects == 0, vim.inspect { notes, selects })
end)

check("resource names are valid in Android", function()
    local name = require("droid.image")._resource_name
    assert(name "24px-Home" == "img_24px_home", name "24px-Home")
    assert(name "new" == "img_new" and name "_x_" == "x" and name "圖" == "image")
end)

check("modules come from the settings script", function()
    local image = require "droid.image"
    local dirs, complete = image._included(
        [[
        pluginManagement { repositories { maven { url = uri("https://x.y/z") }; google { content { includeGroup("a") } } } }
        includeBuild("build-logic")
        include(":app") // include(":gone")
        /* include(":old") */
        include(
            ":core:ui",
            ":core:data",
        )
        include ':legacy', 'plain'
        include([
            ':list',
        ])
        project(":legacy").projectDir = file("old/legacy")
        project(':plain').projectDir = new File(rootDir, '../plain')
        project(":app").projectDir = file("$rootDir/apps/main")
        ]],
        "/p/x"
    )
    assert(complete, "literal includes only")
    assert(
        vim.deep_equal(dirs, {
            [":app"] = "/p/x/apps/main",
            [":core:ui"] = "/p/x/core/ui",
            [":core:data"] = "/p/x/core/data",
            [":legacy"] = "/p/x/old/legacy",
            [":plain"] = "/p/plain",
            [":list"] = "/p/x/list",
        }),
        vim.inspect(dirs)
    )
    _, complete = image._included('include(":app")\nlistOf("a").forEach { include(it) }', "/p")
    assert(not complete)
    _, complete = image._included('include(":feature:$name")', "/p")
    assert(not complete)

    -- A folder that is not included is no module, and a custom build script name does not matter.
    local project = vim.fs.normalize(vim.fs.joinpath(root, "included"))
    write(vim.fs.joinpath(project, "settings.gradle"), { "include ':app', ':feature'" })
    write(vim.fs.joinpath(project, "app/build.gradle"), { "" })
    write(vim.fs.joinpath(project, "feature/feature.gradle"), { "" })
    write(vim.fs.joinpath(project, "sample/build.gradle"), { "" })
    local paths = vim.tbl_map(function(module)
        return module.path
    end, image._modules(project))
    assert(vim.deep_equal(paths, { ":app", ":feature" }), vim.inspect(paths))
end)

check(":DroidImagePicker creates density images", function()
    local java = vim.fs.joinpath(fake_bin, "bin", "java")
    local args = vim.fs.joinpath(root, "java-args")
    write(java, { "#!/bin/sh", ('printf "%%s\\n" "$@" > "%s"'):format(args), "printf 48x48" }, true)
    answers["How to add this image?"] = "Create density images (res/drawable-mdpi to -xxxhdpi)"
    write(vim.fs.joinpath(image_project, "app/src/main/res/drawable-hdpi/star.webp"), { "" })
    local input = vim.ui.input
    vim.ui.input = function(opts, on_answer)
        on_answer(opts.default)
    end
    pick_image("Star.png", ":app")
    vim.ui.input = input
    local got = vim.fn.readfile(args)
    assert(vim.endswith(got[2], "java/DensityImages.java") and vim.endswith(got[3], "/Star.png"), vim.inspect(got))
    assert(vim.endswith(got[4], "app/src/main/res") and got[5] == "star_2.png", vim.inspect(got))
    assert(notified "48x48 dp", vim.inspect(notes))
    -- A format the JDK cannot scale is saved without the question.
    pick_image("photo.webp", ":app")
    assert(#selects == 1 and saved_image "app/src/main/res/drawable/photo.webp", vim.inspect(selects))
end)

check(":DroidImagePicker adds several images, asking each question once", function()
    local java = vim.fs.joinpath(fake_bin, "bin", "java")
    write(java, { "#!/bin/sh", 'printf "<vector/>"' }, true)
    local names = { "Multi.png", "one.svg", "multi.webp", "clip.mp4", "two.svg", "skip.jpg", "last.gif" }
    local paths = {}
    for i, name in ipairs(names) do
        paths[i] = vim.fs.joinpath(pictures, name)
        write(paths[i], { name })
    end
    write(vim.fs.joinpath(image_project, "app/src/main/res/drawable/skip.png"), { "old" })
    answers["Convert these 2 SVGs?"] = "Convert to vector XML (res/drawable)"
    answers["How to add these 2 PNG/JPEG images?"] = "Put as is (res/drawable)"
    answers["Select module for the 6 images:"] = function(items)
        return items[1]
    end
    local input, prompts = vim.ui.input, {}
    vim.ui.input = function(opts, on_answer)
        table.insert(prompts, opts.default)
        -- skip.jpg is taken, and its prompt is dismissed.
        on_answer(opts.default ~= "skip_2" and opts.default or nil)
    end
    pick_image(nil, ":app", nil, paths)
    vim.ui.input = input

    local res = "app/src/main/res/drawable/"
    assert(#selects == 3, vim.inspect(selects))
    assert(saved_image(res .. "multi.png") == "Multi.png", vim.inspect(notes))
    assert(saved_image(res .. "multi_2.webp") == "multi.webp", "a picked image overwrote another")
    assert(vim.deep_equal(prompts, { "multi_2", "skip_2" }), vim.inspect(prompts))
    assert(saved_image(res .. "one.xml") and saved_image(res .. "two.xml"), vim.inspect(notes))
    assert(saved_image(res .. "skip.png") == "old" and not saved_image(res .. "skip_2.jpg"))
    assert(saved_image(res .. "last.gif"), "a dismissed name stopped the images after it")
    assert(notified "clip.mp4: Android has no drawable" and notified "Added 5 of 6 images to :app", vim.inspect(notes))
end)

check("DensityImages.java scales an image for each density", function()
    if vim.fn.executable "java" == 0 then
        return
    end
    -- An 8x8 grey PNG with alpha, which Java2D would brighten.
    local png = vim.fs.joinpath(root, "grey.png")
    local file = assert(io.open(png, "wb"))
    file:write(
        vim.base64.decode "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAQAAABuBnYAAAAAEElEQVR42mNo+I8KGQZGAABhH1/BsNR/aAAAAABJRU5ErkJggg=="
    )
    file:close()
    local res = vim.fs.joinpath(root, "scaled")
    local out = vim.system({
        "java",
        "-Djava.awt.headless=true",
        vim.api.nvim_get_runtime_file("java/DensityImages.java", false)[1],
        png,
        res,
        "grey.png",
    }):wait()
    assert(out.code == 0 and out.stdout == "2x2", vim.inspect(out))
    for density, width in pairs { mdpi = 2, hdpi = 3, xhdpi = 4, xxhdpi = 6, xxxhdpi = 8 } do
        local data = assert(io.open(vim.fs.joinpath(res, "drawable-" .. density, "grey.png"), "rb")):read "*a"
        assert(data:byte(20) == width and data:byte(24) == width, density)
    end
end)
