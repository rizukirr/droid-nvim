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
