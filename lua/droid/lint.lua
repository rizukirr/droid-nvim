--- :DroidLint: check the whole project with kotlin-lsp's inspections, or one
--- module with Gradle's Android Lint. Both fill the quickfix list.

local lsp_client = require "droid.lsp.client"

local M = {}

local KOTLIN_TITLE = "Kotlin inspections"
local ANDROID_TITLE = "Android Lint"

--- The token kotlin-lsp streams its reports under.
local TOKEN = "droid/lint"

--- Reports of the run in progress, one per file.
---@type table[]|nil
local reports = nil

---@param title string
---@param items table[]
---@param summary string
local function finish(title, items, summary)
    vim.fn.setqflist({}, " ", { title = title, items = items })
    if #items > 0 then
        vim.cmd "botright copen"
    end
    vim.notify(summary, vim.log.levels.INFO)
end

---@param count integer
---@param noun string
local function plural(count, noun)
    return ("%d %s%s"):format(count, noun, count == 1 and "" or "s")
end

--- Take the partial results of an inspection run out of `$/progress`. Neovim
--- and progress plugins expect work progress there, not a list of reports.
---@param params table
---@return boolean consumed
function M.on_progress(params)
    if params.token ~= TOKEN then
        return false
    end
    if reports then
        vim.list_extend(reports, vim.islist(params.value) and params.value or {})
    end
    return true
end

local TYPES = { "E", "W", "I", "N" }

--- The problems of file reports as quickfix items, without the ones the user
--- suppresses in the editor.
---@param list table[]
---@param encoding string
---@return table[]
function M._items(list, encoding)
    local items = {}
    for _, report in ipairs(list) do
        local path = vim.uri_to_fname(report.uri)
        local problems = require("droid.lsp.diagnostics").filter_file(
            vim.tbl_map(function(d)
                return { lnum = d.range.start.line, code = d.code, severity = d.severity or 2, lsp = d }
            end, report.diagnostics or {}),
            path
        )
        local locations = vim.tbl_map(function(p)
            return { uri = report.uri, range = p.lsp.range, problem = p }
        end, problems)
        for _, item in ipairs(vim.lsp.util.locations_to_items(locations, encoding)) do
            local problem = item.user_data.problem
            item.user_data = nil
            item.text = (problem.lsp.message:gsub("%s*\n%s*", " "))
            item.type = TYPES[problem.severity]
            table.insert(items, item)
        end
    end
    table.sort(items, function(a, b)
        if a.filename ~= b.filename then
            return a.filename < b.filename
        end
        return a.lnum == b.lnum and a.col < b.col or a.lnum < b.lnum
    end)
    return items
end

--- Check every Kotlin file of the project with kotlin-lsp.
function M.kotlin()
    local client = lsp_client.kotlin { bufnr = 0 } or lsp_client.kotlin()
    if not client then
        vim.notify("kotlin-lsp is not running. Open a Kotlin file of the project first", vim.log.levels.WARN)
        return
    end
    local experimental = (client.server_capabilities or {}).experimental
    if type(experimental) ~= "table" or not experimental.inspectCode then
        vim.notify("This kotlin-lsp cannot check a whole project. It needs 271.4960.0 or newer", vim.log.levels.WARN)
        return
    end
    if require("droid.lsp.kotlin.sync").is_importing() then
        vim.notify("kotlin-lsp is still importing the project. Try again once it is done", vim.log.levels.WARN)
        return
    end
    if reports then
        vim.notify("The project is already being checked", vim.log.levels.WARN)
        return
    end
    reports = {}
    vim.notify("Checking the project's Kotlin code...", vim.log.levels.INFO)
    local sent = client:request("intellij/inspectCode", {
        scope = vim.empty_dict(),
        includeCompilerErrors = true,
        partialResultToken = TOKEN,
        workDoneToken = TOKEN .. "/work",
    }, function(err, result)
        local list = reports or {}
        reports = nil
        if err then
            vim.notify("kotlin-lsp could not check the project: " .. (err.message or ""), vim.log.levels.ERROR)
            return
        end
        result = result or {}
        local items = M._items(list, client.offset_encoding)
        local summary = ("%s in %s"):format(plural(#items, "problem"), plural(result.files or #list, "file"))
        if type(result.incompleteReason) == "string" then
            summary = summary .. ", but the check stopped early: " .. result.incompleteReason
        end
        finish(KOTLIN_TITLE, items, summary)
    end)
    if not sent then
        reports = nil
        vim.notify("kotlin-lsp is not running", vim.log.levels.ERROR)
    end
end

--- Forget a run whose server went away, so the next one can start.
function M.reset()
    reports = nil
end

local ENTITIES = { lt = "<", gt = ">", quot = '"', apos = "'", amp = "&" }

---@param text string
---@return string
local function unescape(text)
    return (
        text:gsub("&(#?x?)(%w+);", function(kind, value)
            if kind == "" then
                return ENTITIES[value]
            end
            local code = tonumber(value, kind == "#x" and 16 or 10)
            return code and vim.fn.nr2char(code, true)
        end)
    )
end

--- Read the issues of a lint-results XML report.
---@param xml string
---@param dir string what relative paths start from
---@return table[] quickfix items
function M._parse_report(xml, dir)
    local items = {}
    -- `>` may stand unescaped in an attribute, so issues are cut at their end tag.
    for issue in xml:gmatch "<issue%s(.-)</issue>" do
        local function attribute(text, name)
            local value = (" " .. text):match("%s" .. name .. '%s*=%s*"([^"]*)"')
            return value and unescape(value)
        end
        local location = issue:match "<location%s+(.*)"
        local file = location and attribute(location, "file")
        if file then
            local absolute = file:match "^/" or file:match "^%a:[/\\]"
            local severity = attribute(issue, "severity") or ""
            table.insert(items, {
                filename = vim.fs.normalize(absolute and file or vim.fs.joinpath(dir, file)),
                lnum = tonumber(attribute(location, "line")) or 1,
                col = tonumber(attribute(location, "column")) or 1,
                text = ("%s [%s]"):format(
                    (attribute(issue, "message") or ""):gsub("%s*\n%s*", " "),
                    attribute(issue, "id") or "lint"
                ),
                type = (severity == "Fatal" or severity == "Error") and "E" or severity == "Warning" and "W" or "I",
            })
        end
    end
    return items
end

--- Run Android Lint on the current file's module, through Gradle. The `lint`
--- task checks the module's default variant.
function M.android()
    local gradle = require "droid.gradle"
    local g = gradle.find_gradlew()
    if not g then
        return
    end
    local file = vim.api.nvim_buf_get_name(0)
    local dir, path = require("droid.lsp.kotlin.tests")._module(file ~= "" and file or vim.fn.getcwd(), g.cwd)
    if not dir then
        vim.notify("Open a file of the module to check first", vim.log.levels.WARN)
        return
    end
    vim.notify(
        ("Running Android Lint on %s, see the droid panel..."):format(path:gsub("(.):$", "%1")),
        vim.log.levels.INFO
    )
    gradle.run(g, { path .. "lint" }, function(success, code, _, errors, output)
        -- Lint fails the build when it finds errors, after writing its report.
        if not success and not output:find("Lint found", 1, true) then
            vim.notify(("Android Lint failed (exit code: %d)%s"):format(code, errors), vim.log.levels.ERROR)
            return
        end
        local newest, newest_time
        for _, report in ipairs(vim.fn.glob(vim.fs.joinpath(dir, "build", "reports", "lint-results*.xml"), true, true)) do
            local time = vim.fn.getftime(report)
            if not newest or time > newest_time then
                newest, newest_time = report, time
            end
        end
        if not newest then
            vim.notify("Android Lint wrote no XML report in " .. dir .. "/build/reports", vim.log.levels.ERROR)
            return
        end
        local items = M._parse_report(table.concat(vim.fn.readfile(newest), "\n"), dir)
        finish(ANDROID_TITLE, items, ("Android Lint found %s"):format(plural(#items, "problem")))
    end)
end

return M
