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
---@param since {sec: integer, nsec: integer} start of the run, older reports are from earlier runs
---@return table[] cases
function M._read_reports(dir, since)
    local cases = {}
    for _, path in ipairs(vim.fn.glob(vim.fn.escape(dir, "[]*?{}") .. "/*.xml", false, true)) do
        local stat = vim.uv.fs_stat(path)
        local m = stat and stat.mtime
        if m and (m.sec > since.sec or (m.sec == since.sec and m.nsec >= since.nsec)) then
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
---@param errors? string the build errors part of the message, see droid.build_errors
function M._report(cases, success, root, file, errors)
    if #cases == 0 then
        -- The build failed before the tests, and the panel is open on why.
        vim.notify(
            success and "No test results found" or "Tests did not run, see the droid panel" .. (errors or ""),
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
    local port
    if debug then
        port = free_port()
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
    local since = vim.uv.clock_gettime "realtime"
    buffer.run_task(cmd, opts, function(success, code, _, output)
        -- -1: not started, and run_task said why.
        if code == -1 then
            return
        end
        if debug then
            for _, session in pairs(dap.sessions()) do
                if (session.config or {}).port == port and not session.closed then
                    session:close()
                end
            end
        end
        -- Stopping the run (SIGHUP from jobstop, or SIGTERM) is not a failure.
        if code == 129 or code == 143 then
            return
        end
        local cases = M._read_reports(vim.fs.joinpath(dir, "build", "test-results", task), since)
        M._report(cases, success, g.cwd, file, require("droid.build_errors").report(output or "", code, g.cwd))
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
