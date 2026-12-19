# test-runner: Implementation Plan

**Spec:** docs/specs/2026-12-19-test-runner-design.md
**Goal:** Run and debug JVM unit tests from the editor, in Android and Kotlin JVM modules.
**Architecture:** A new module `droid.lsp.kotlin.tests` turns a test id into a Gradle test run in the droid panel, attaches nvim-dap when debugging, and reads Gradle's XML results into the quickfix list. An init script in the plugin sets the output and the debug port.

## Global constraints
- No new dependency. nvim-dap stays optional and is needed only to debug.
- No change in the project: the Gradle settings come from an init script in the plugin, passed on the command line.
- Gradle 7.6 or later, for the `--rerun` option.
- No attribution lines in commits.
- Style: `stylua --check lua tests` exits 0.

### Task 1: Run a test through Gradle and read its results → verify: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua && stylua --check lua tests` exits 0

**Blocked by:** none

**Files:**
- Create: `gradle/droid-tests.init.gradle`
- Create: `lua/droid/lsp/kotlin/tests.lua`
- Modify: `lua/droid/buffer.lua` (`run_task`)
- Modify: `tests/lsp_spec.lua` (append)

- [x] Step 1: Create `gradle/droid-tests.init.gradle`:

```groovy
// Passed with -I when droid.nvim runs a test: prints each result, and makes
// the test JVM wait for a debugger when droid names a port.
allprojects {
    tasks.withType(Test).configureEach {
        testLogging {
            events 'passed', 'failed', 'skipped', 'standardOut', 'standardError'
            exceptionFormat = 'full'
        }
        def debugPort = project.findProperty('droid.test.debugPort')
        if (debugPort) {
            debugOptions {
                enabled = true
                server = true
                suspend = true
                port = debugPort as Integer
            }
        }
    }
}
```

- [x] Step 2: In `lua/droid/buffer.lua`, `run_task`: change the `opts` annotation to `---@param opts? { cwd?: string, env?: table<string, string>, on_stdout?: fun(job: integer, data: string[]) }` and add `on_stdout = opts and opts.on_stdout,` after the `env` line of the `jobstart` options.

- [x] Step 3: Create `lua/droid/lsp/kotlin/tests.lua`:

```lua
--- Run and debug JVM unit tests through Gradle's own test task. The server
--- names the tests, but its own launch asks Gradle for a task that Android
--- modules do not have, so droid runs the module's test task itself.

local buffer = require "droid.buffer"
local lsp_client = require "droid.lsp.client"
local stacktrace = require "droid.stacktrace"

local M = {}

local QUICKFIX_TITLE = "Test failures"

---@class droid.TestArgs
---@field testId string `com.app.FooTest` or `com.app.FooTest#bar`
---@field moduleName string e.g. `App.app.debugUnitTest`
---@field uri string the test's file

---@type { args: droid.TestArgs, debug: boolean }|nil
local last = nil

--- The Gradle test task of a module's source set, or nil for tests that run
--- on a device.
---@param module_name string
---@return string|nil
function M._task(module_name)
    local source_set = module_name:match "([^.]+)$" or "test"
    if source_set:match "[aA]ndroidTest$" then
        return nil
    end
    if source_set:match "UnitTest$" then
        return "test" .. source_set:sub(1, 1):upper() .. source_set:sub(2)
    end
    return source_set
end

--- The module directory of a file and its Gradle path, such as `:app:`.
--- vibekit: the path follows the directories, so a module whose projectDir is
--- set elsewhere in settings.gradle is not found. Ask Gradle if that matters.
---@param file string
---@param root string
---@return string dir, string gradle_path
function M._module(file, root)
    local script = vim.fs.find({ "build.gradle.kts", "build.gradle" }, {
        path = vim.fs.dirname(file),
        upward = true,
        stop = vim.fs.dirname(root),
    })[1]
    local dir = script and vim.fs.dirname(script) or root
    local rel = dir:sub(#root + 2)
    return dir, rel == "" and ":" or (":" .. rel:gsub("/", ":") .. ":")
end

---@param text string
---@return string
local function unescape(text)
    local named = { lt = "<", gt = ">", quot = '"', apos = "'", amp = "&" }
    return (
        text:gsub("&(#?)(%w+);", function(numeric, name)
            if numeric == "" then
                return named[name]
            end
            local code = name:match "^x" and tonumber(name:sub(2), 16) or tonumber(name)
            return code and vim.fn.nr2char(code, true)
        end)
    )
end

--- The test cases of one JUnit XML report.
---@param xml string
---@return { class: string, name: string, status: "passed"|"failed"|"skipped", message: string, details: string }[]
function M._parse_report(xml)
    -- What a test printed is CDATA, and may look like a test case.
    xml = xml:gsub("<!%[CDATA%[.-%]%]>", "")
    local cases, pos = {}, 1
    while true do
        local _, stop, attrs = xml:find("<testcase(%s.-)>", pos)
        if not stop then
            return cases
        end
        local case = {
            class = unescape(attrs:match '%sclassname="(.-)"' or ""),
            name = unescape(attrs:match '%sname="(.-)"' or ""),
            status = "passed",
            message = "",
            details = "",
        }
        pos = stop + 1
        if attrs:sub(-1) ~= "/" then
            local first, close = xml:find("</testcase>", pos, true)
            local body = xml:sub(pos, (first or 0) - 1)
            pos = (close or #xml) + 1
            local failure, details = body:match "<failure(.-)>(.-)</failure>"
            if failure then
                case.status = "failed"
                case.message = unescape(failure:match '%smessage="(.-)"' or "")
                case.details = unescape(details)
            elseif body:find "<skipped" then
                case.status = "skipped"
            end
        end
        cases[#cases + 1] = case
    end
end

--- The quickfix item of a failed test: the first stack frame in the test's own
--- class, which is the line that asserted, else the file the run started from.
---@param case { class: string, name: string, message: string, details: string }
---@param root string
---@param fallback string
---@param cache table
---@return table
function M._failure_item(case, root, fallback, cache)
    local item = { filename = fallback, lnum = 1, type = "E" }
    local message = vim.split(case.message, "\n")[1]
    item.text = case.name .. (message ~= "" and (": " .. message) or "")
    for line in case.details:gmatch "[^\n]+" do
        -- A Kotlin test name in backticks keeps its spaces in the frame.
        local reference, file, lnum = line:match "^%s*at%s+(.-)%(([^():]+):(%d+)%)"
        local class = reference and reference:gsub("^.*/", ""):match "^(.*)%.[^.]*$"
        if class and (class == case.class or vim.startswith(class, case.class .. "$")) then
            local path = stacktrace.resolve({ class = class, file = file }, root, cache)
            if path then
                item.filename, item.lnum = path, tonumber(lnum)
            end
            break
        end
    end
    return item
end

--- Read the reports a run wrote into `dir`.
---@param dir string
---@param since integer seconds, older reports are from earlier runs
---@return table[] cases
function M._read_reports(dir, since)
    local cases = {}
    for _, path in ipairs(vim.fn.glob(vim.fn.escape(dir, "[]*?{}") .. "/*.xml", false, true)) do
        local stat = vim.uv.fs_stat(path)
        if stat and stat.mtime.sec >= since then
            vim.list_extend(cases, M._parse_report(table.concat(vim.fn.readfile(path), "\n")))
        end
    end
    return cases
end

--- Report a finished run: the counts in one message, the failures in quickfix.
---@param cases table[]
---@param success boolean whether Gradle exited with 0
---@param root string
---@param file string
function M._report(cases, success, root, file)
    if #cases == 0 then
        -- The build failed before the tests, and the panel is open on why.
        vim.notify(
            success and "No test results found" or "Tests did not run, see the droid panel",
            success and vim.log.levels.WARN or vim.log.levels.ERROR
        )
        return
    end
    local counts, items, cache = { passed = 0, failed = 0, skipped = 0 }, {}, {}
    for _, case in ipairs(cases) do
        counts[case.status] = counts[case.status] + 1
        if case.status == "failed" then
            items[#items + 1] = M._failure_item(case, root, file, cache)
        end
    end
    -- A rerun replaces droid's list, and any other list stays in the history.
    local ours = vim.fn.getqflist({ title = 0 }).title == QUICKFIX_TITLE
    if #items > 0 or ours then
        vim.fn.setqflist({}, ours and "r" or " ", { title = QUICKFIX_TITLE, items = items })
    end
    local parts = {}
    for _, status in ipairs { "failed", "passed", "skipped" } do
        if counts[status] > 0 then
            parts[#parts + 1] = counts[status] .. " " .. status
        end
    end
    local text = "Tests: " .. table.concat(parts, ", ")
    if #items > 0 then
        text = text .. ". :copen lists the failures"
    elseif not success then
        text = text .. ", but Gradle failed, see the droid panel"
    end
    vim.notify(text, success and vim.log.levels.INFO or vim.log.levels.ERROR)
end

---@return integer|nil
local function free_port()
    local socket = assert(vim.uv.new_tcp())
    socket:bind("127.0.0.1", 0)
    local name = socket:getsockname()
    socket:close()
    return name and name.port
end

--- Attach nvim-dap to the test JVM waiting on `port`.
---@param dap table
---@param port integer
---@param name string
local function attach(dap, port, name)
    local droid_dap = require "droid.lsp.dap"
    if not dap.adapters[droid_dap.JVM] then
        dap.adapters[droid_dap.JVM] = droid_dap.adapter()
    end
    dap.run { type = droid_dap.JVM, request = "attach", name = name, hostName = "localhost", port = port }
end

--- Run or debug one test class or method.
---@param args droid.TestArgs
---@param debug boolean
function M.run(args, debug)
    local has_dap, dap = pcall(require, "dap")
    if debug and not has_dap then
        vim.notify("droid.nvim: debugging a test needs nvim-dap", vim.log.levels.WARN)
        return
    end
    local task = M._task(args.moduleName or "")
    if not task then
        vim.notify("droid.nvim: tests that run on a device are not supported yet", vim.log.levels.WARN)
        return
    end
    local gradle = require "droid.gradle"
    local g = gradle.find_gradlew()
    if not g then
        return
    end
    local file = vim.uri_to_fname(args.uri)
    local buf = vim.fn.bufnr(file)
    if buf ~= -1 and vim.bo[buf].modified then
        vim.notify("Gradle runs the saved file, so unsaved changes are not in this run", vim.log.levels.WARN)
    end

    local dir, path = M._module(file, g.cwd)
    local cmd = vim.iter({
        g.gradlew,
        "--console=plain",
        "-I",
        vim.api.nvim_get_runtime_file("gradle/droid-tests.init.gradle", false)[1],
        path .. task,
        "--rerun",
        "--tests",
        (args.testId:gsub("#", ".")),
    })
        :flatten(math.huge)
        :totable()
    local opts = { cwd = g.cwd, env = gradle.sdk_env() }
    if debug then
        local port = free_port()
        cmd[#cmd + 1] = "-Pdroid.test.debugPort=" .. port
        local seen, attached = "", false
        opts.on_stdout = function(_, data)
            if attached then
                return
            end
            -- The line may arrive in pieces.
            seen = seen .. table.concat(data, "\n")
            if seen:find("Listening for transport", 1, true) then
                attached = true
                vim.schedule(function()
                    attach(dap, port, "Debug " .. args.testId)
                end)
            end
        end
    end

    last = { args = args, debug = debug }
    local since = os.time()
    buffer.run_task(cmd, opts, function(success, code)
        -- -1: not started, and run_task said why.
        if code == -1 then
            return
        end
        local cases = M._read_reports(vim.fs.joinpath(dir, "build", "test-results", task), since)
        M._report(cases, success, g.cwd, file)
    end)
end

--- Run the last test again, in the same mode.
function M.run_last()
    if not last then
        vim.notify("No test has run yet", vim.log.levels.WARN)
        return
    end
    M.run(last.args, last.debug)
end

--- The `intellij.jvm.runTest` command of a Run Test or Debug Test lens.
---@param command lsp.Command
function M.run_lens(command)
    local args = command.arguments and command.arguments[1]
    if type(args) ~= "table" or type(args.testId) ~= "string" or type(args.uri) ~= "string" then
        return
    end
    M.run(args, args.noDebug == false)
end

--- The test for a cursor line: the innermost method or class around it that is
--- a test, else the first test class of the file.
---@param tests table[] the server's tests, each with the range of its name
---@param symbols lsp.DocumentSymbol[]
---@param row integer 0-based
---@return table|nil
function M._pick(tests, symbols, row)
    local by_name = {}
    local function key(position)
        return position.line .. ":" .. position.character
    end
    for _, test in ipairs(tests) do
        by_name[key(test.range.start)] = test
    end
    local found
    local function walk(list)
        for _, symbol in ipairs(list or {}) do
            if symbol.range.start.line <= row and row <= symbol.range["end"].line then
                found = by_name[key(symbol.selectionRange.start)] or found
                walk(symbol.children)
            end
        end
    end
    walk(symbols)
    if found then
        return found
    end
    for _, test in ipairs(tests) do
        if test.kind == "SUITE" then
            return test
        end
    end
    return nil
end

--- Run or debug the test at the cursor.
---@param debug boolean
function M.run_at_cursor(debug)
    local client = lsp_client.kotlin { bufnr = 0 }
    if not client then
        vim.notify("kotlin_ls not attached (required to find tests)", vim.log.levels.WARN)
        return
    end
    local buf = vim.api.nvim_get_current_buf()
    local uri = vim.uri_from_bufnr(buf)
    local row = vim.api.nvim_win_get_cursor(0)[1] - 1
    client:request("workspace/executeCommand", {
        command = "intellij.jvm.discoverTestsInFile",
        arguments = { { uri = uri } },
    }, function(err, tests)
        if err then
            vim.notify("Could not list the tests: " .. tostring(err.message or err), vim.log.levels.ERROR)
            return
        end
        if type(tests) ~= "table" or #tests == 0 then
            vim.notify("No tests found in this file. The import may still be running", vim.log.levels.WARN)
            return
        end
        client:request("textDocument/documentSymbol", { textDocument = { uri = uri } }, function(_, symbols)
            local test = M._pick(tests, type(symbols) == "table" and symbols or {}, row)
            if not test then
                vim.notify("No test at the cursor", vim.log.levels.WARN)
                return
            end
            M.run({ testId = test.id, moduleName = test.moduleName, uri = uri }, debug)
        end, buf)
    end, buf)
end

return M
```

- [x] Step 4: Append to `tests/lsp_spec.lua`:

```lua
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
            { testId = "demo.CalcTest#adds", moduleName = "p.test", uri = "file:///p/src/test/CalcTest.kt", noDebug = true },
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
    assert(messages[#messages]:find("nvim%-dap"), messages[#messages])
    assert(#commands == 2, vim.inspect(commands))

    local buf = vim.fn.bufadd "/p/Unsaved.kt"
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "x" })
    jvm_tests.run({ testId = "A", moduleName = "p.test", uri = "file:///p/Unsaved.kt" }, false)
    assert(messages[#messages]:find("unsaved", 1, true), messages[#messages])
    vim.api.nvim_buf_delete(buf, { force = true })

    panel.run_task, gradle.find_gradlew, vim.notify = run_task, find_gradlew, notify
end)
```

- [x] Step 5: Run `stylua lua tests`, then `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua && stylua --check lua tests`
- [x] Step 6: Commit as `feat: run and debug JVM tests through Gradle`

### Task 2: Lenses, commands and README → verify: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua && nvim --headless -u NONE --cmd "set rtp+=." -l tests/android_spec.lua && stylua --check lua tests && grep -q DroidTestLast README.md` exits 0

**Blocked by:** Task 1

**Files:**
- Modify: `lua/droid/lsp/kotlin/init.lua` (`_init_options`, the `commands` table, the code lens comment)
- Modify: `lua/droid/lsp/commands.lua`
- Modify: `lua/droid/config.lua:38`
- Modify: `README.md`
- Modify: `tests/lsp_spec.lua`

- [ ] Step 1: In `lua/droid/lsp/kotlin/init.lua`, after `opts.runMainCodeLens = true` add:

```lua
    -- And the `intellij.jvm.runTest` command of the Run Test/Debug Test lenses.
    opts.runTestCodeLens = true
```

In the `commands` table, change the comment to `-- The commands of the lenses above `main` and above tests.` and add:

```lua
            ["intellij.jvm.runTest"] = function(command)
                require("droid.lsp.kotlin.tests").run_lens(command)
            end,
```

Change the comment `-- Show code lenses (Run and Debug above `main`) when kotlin_ls attaches` to `-- Show code lenses (above `main` and above tests) when kotlin_ls attaches`.

- [ ] Step 2: In `lua/droid/lsp/commands.lua`, after the `DroidGoToTest` command add:

```lua
    -- Run or debug the test at the cursor (Kotlin LSP specific)
    cmd("DroidTest", function(opts)
        local mode = opts.fargs[1]
        if mode and mode ~= "debug" then
            vim.notify("Usage: :DroidTest [debug]", vim.log.levels.WARN)
            return
        end
        require("droid.lsp.kotlin.tests").run_at_cursor(mode == "debug")
    end, { nargs = "?", complete = complete_from { "debug" } })

    -- Run the last test again, in the same mode
    cmd("DroidTestLast", function()
        require("droid.lsp.kotlin.tests").run_last()
    end, {})
```

- [ ] Step 3: In `lua/droid/config.lua:38`, change the comment to `-- Show Run/Debug lenses above main functions and tests; main and debugging need nvim-dap`. In the `README.md` config block, change the `code_lens` comment to `-- Run/Debug lenses above main and tests; `grx` runs one`.

- [ ] Step 4: In `README.md`, before the heading `### Editor experience (Kotlin)`, add:

```markdown
### Running tests (Kotlin)

Run Test and Debug Test lenses show above each test class and test method, and `grx` runs the one on the line. They cover unit tests that run on your computer, in Android modules (`src/test`) and in Kotlin JVM modules. Tests that need a device (`src/androidTest`) are not supported.

| Command | Description |
|---------|-------------|
| `:DroidTest` | Run the test around the cursor: the method, else its class |
| `:DroidTest debug` | Debug it, stopping at your nvim-dap breakpoints |
| `:DroidTestLast` | Run the last test again, in the same mode |

droid runs the module's own Gradle test task in the droid panel, so a test behaves as it does on the command line. Failed tests go to the quickfix list, each on the line that failed, and `gf` on a stack frame in the panel opens its source. Save your files first, since Gradle runs what is on disk. `:DroidGradleStop` stops a run.

It needs Gradle 7.6 or later, and nvim-dap for debugging.
```

In the Kotlin command table, after the `:DroidGoToSuper` row, add:

```markdown
| `:DroidTest [debug]` | Run or debug the test around the cursor (Kotlin only) |
| `:DroidTestLast` | Run the last test again (Kotlin only) |
```

- [ ] Step 5: In `tests/lsp_spec.lua`, in the check named `init options carry runMainCodeLens and the completion case sensitivity`, add after the `runMainCodeLens` assert: `assert(opts.runTestCodeLens == true, vim.inspect(opts))`.

- [ ] Step 6: Run the clause.
- [ ] Step 7: Commit as `feat: test lenses, :DroidTest and :DroidTestLast`
