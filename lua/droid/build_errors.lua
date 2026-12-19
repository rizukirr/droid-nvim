--- Compiler and build script errors from Gradle's output, for the quickfix list.

local M = {}

local QUICKFIX_TITLE = "Build errors"

--- The source of a resource aapt2 names by module and source set, such as
--- `com.example.app-main-42:/layout/home.xml`. Merged files have none.
---@param name string
---@param root string
---@return string|nil
local function resource_source(name, root)
    local module, source_set, rel = name:match "^.*%.(.+)%-(%w+)%-%d+:(/.+)$"
    if not module then
        return nil
    end
    -- vibekit: modules up to three directories deep, named after their directory.
    for _, depth in ipairs { "", "*/", "*/*/" } do
        local tail = ("/%s%s/src/%s/res%s"):format(depth, module, source_set, rel)
        local found = vim.fn.glob(vim.fn.escape(root, "[]*?{}\\") .. tail, true, true)
        if found[1] then
            return found[1]
        end
    end
end

--- The location an output line names, or nil when the line is no error.
---@param line string
---@return string|nil file, string|nil lnum, string|nil col, string|nil text
local function locate(line)
    local kotlin = line:match "^e: (.+)$"
    if kotlin then
        kotlin = kotlin:gsub("^%[%w+%] ", "") -- "[ksp] "
        local file, lnum, col, text = kotlin:match "^(.-%.%w+):(%d+):(%d+):? (.+)$"
        if not file then
            -- Kotlin before 1.8.
            file, lnum, col, text = kotlin:match "^(.-%.%w+): %((%d+), (%d+)%): (.+)$"
        end
        if not file then
            file, lnum, text = kotlin:match "^(.-%.%w+):(%d+): (.+)$"
        end
        if file and file:match "^file:" then
            file = vim.uri_to_fname(file)
        end
        return file, lnum, col, text
    end
    -- Resource merger.
    local file, lnum, col, text = line:match "^ERROR: ?(.-%.%w+):(%d+):(%d+): (.+)$"
    if file then
        return file, lnum, col, text
    end
    -- javac and aapt2.
    file, lnum, text = line:match "^%s*(.-%.%w+):(%d+): error: (.+)$"
    return file, lnum, nil, text
end

--- The errors in `output` that point into an existing file, as quickfix items.
---@param output string what Gradle wrote to the terminal, escape codes included
---@param root string the Gradle root
---@return table[] items
function M.parse(output, root)
    -- Colours go. A cursor move starts a new piece of text, such as an error
    -- after the progress bar.
    output = output:gsub("\27%[[%d;]*m", ""):gsub("\27%[[%d;?]*%a", "\n"):gsub("\r", "\n")
    local lines = vim.iter(vim.split(output, "\n"))
        :filter(function(line)
            return line:find "%S" ~= nil
        end)
        :totable()
    local items, seen, at = {}, {}, {}

    local function add(file, lnum, col, text)
        file = vim.fs.normalize(resource_source(file, root) or file)
        -- Gradle repeats javac's errors in its summary.
        local key = table.concat({ file, lnum, text }, "\0")
        if seen[key] or not vim.uv.fs_stat(file) then
            return
        end
        seen[key], at[file .. "\0" .. lnum] = true, true
        items[#items + 1] = { filename = file, lnum = tonumber(lnum), col = tonumber(col), text = text, type = "E" }
    end

    for i, line in ipairs(lines) do
        local file, lnum, col, text = locate(line)
        if file then
            add(file, lnum, col, text)
        end
        -- Manifest merger: the message is on the next line.
        file, lnum, col = line:match "^%s*(.-%.xml):(%d+):(%d+)[%d:%-]* Error:$"
        if file and lines[i + 1] then
            add(file, lnum, col, vim.trim(lines[i + 1]))
        end
        -- A resource file that is not valid XML.
        file, lnum, col = line:match "resource file: (.-%.xml): .*%[row,col%]:%[(%d+),(%d+)%]"
        if file then
            local text = (lines[i + 1] or ""):match "Message: (.+)$" or "Not valid XML"
            add(file, lnum, col, (text:gsub("%)%. Check logs for more details%.$", "")))
        end
        -- A build script, under "* Where:". A Kotlin script that does not
        -- compile already has its own "e:" line.
        file, lnum = line:match "^%u[%a ]+ '(.+)' line: (%d+)$"
        if file and not at[vim.fs.normalize(file) .. "\0" .. lnum] then
            for j = i + 1, #lines - 1 do
                if lines[j]:match "^%* What went wrong:" then
                    -- The summary, then the cause as "> ...".
                    local cause = (lines[j + 2] or ""):match "^> .+$"
                    add(file, lnum, nil, vim.trim(lines[j + 1]) .. (cause and " " .. cause or ""))
                    break
                end
            end
        end
    end
    return items
end

--- Put a finished run's errors in the quickfix list. A run without any empties
--- the list of the run before it, and leaves every other list alone.
---@param output string
---@param exit_code integer
---@param root string the Gradle root
---@return string hint to end the failure message with, empty without errors
function M.report(output, exit_code, root)
    -- Not started, or stopped by the user: SIGHUP from jobstop, or SIGTERM.
    if exit_code == -1 or exit_code == 129 or exit_code == 143 then
        return ""
    end
    local items = exit_code ~= 0 and M.parse(output, root) or {}
    local ours = vim.fn.getqflist({ title = 0 }).title == QUICKFIX_TITLE
    if #items > 0 or ours then
        vim.fn.setqflist({}, ours and "r" or " ", { title = QUICKFIX_TITLE, items = items })
    end
    if #items == 0 then
        return ""
    end
    return (". %d build error%s, :copen lists %s"):format(
        #items,
        #items == 1 and "" or "s",
        #items == 1 and "it" or "them"
    )
end

return M
