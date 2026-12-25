--- :DroidHover: Neovim's hover, and the signature from the definition when
--- kotlin-lsp has no answer. It has none for library functions that take a
--- @Composable block, such as Button or Column.

local lsp_client = require "droid.lsp.client"

local M = {}

--- Split at the commas that are not inside brackets.
---@param text string
---@return string[]
local function split_parameters(text)
    local parts, depth, from = {}, 0, 1
    -- An arrow's `>` closes nothing.
    local plain = text:gsub("%->", "  ")
    for i = 1, #plain do
        local char = plain:sub(i, i)
        if char:find "[%(%[{<]" then
            depth = depth + 1
        elseif char:find "[%)%]}>]" then
            depth = depth - 1
        elseif char == "," and depth == 0 then
            table.insert(parts, vim.trim(text:sub(from, i - 1)))
            from = i + 1
        end
    end
    local last = vim.trim(text:sub(from))
    if last ~= "" then
        table.insert(parts, last)
    end
    return parts
end

--- A declaration's signature: no body, no package names, and one parameter per
--- line when there are several.
---@param declaration string source of the declaration, decompiled or not
---@return string[] lines
function M._signature(declaration)
    local text = declaration:gsub("/%*%*.-%*/", ""):gsub("@[%w_.]*Composable%a*Target%s*%b()", "")
    text = text:gsub("%f[%w_]%l[%w_]*%.%f[%w_]", ""):gsub("= COMPILED_CODE", "= ...")
    text = vim.trim((text:gsub("%s+", " ")))

    local lines = {}
    while true do
        local annotation, rest = text:match "^(@[%w_.:]+%b())%s+(.*)$"
        if not annotation then
            annotation, rest = text:match "^(@[%w_.:]+)%s+(.*)$"
        end
        if not annotation then
            break
        end
        table.insert(lines, annotation)
        text = rest
    end

    local head, parameters, tail = text:match "^(.-%f[%w]fun%f[%W][^%(]*)(%b())([^{=]*)"
    if not head then
        table.insert(lines, vim.trim(text:match "^[^{]*"))
        return lines
    end
    tail = vim.trim(tail)
    local parts = split_parameters(parameters:sub(2, -2))
    if #parts < 2 then
        table.insert(lines, head .. parameters .. tail)
        return lines
    end
    table.insert(lines, head .. "(")
    for _, part in ipairs(parts) do
        table.insert(lines, "    " .. part .. ",")
    end
    table.insert(lines, ")" .. tail)
    return lines
end

--- Read the declarations that locations in libraries point to.
---@param client vim.lsp.Client
---@param locations table[]
---@param callback fun(signatures: string[][])
local function read_signatures(client, locations, callback)
    local signatures, sources = {}, {}
    local function step(i)
        local location = locations[i]
        if not location then
            callback(signatures)
            return
        end
        local uri = location.targetUri or location.uri
        local range = location.targetRange or location.range
        local function add(code)
            sources[uri] = code
            local lines = vim.split(code, "\r?\n")
            local source = table.concat(vim.list_slice(lines, range.start.line + 1, range["end"].line + 1), "\n")
            if source:find "%S" then
                table.insert(signatures, M._signature(source))
            end
            step(i + 1)
        end
        if sources[uri] then
            add(sources[uri])
        elseif uri:match "^jar:" or uri:match "^jrt:" then
            client:request(
                "workspace/executeCommand",
                { command = "decompile", arguments = { uri } },
                function(_, result)
                    local code = type(result) == "table" and result.code or result
                    add(type(code) == "string" and code or "")
                end
            )
        else
            step(i + 1)
        end
    end
    step(1)
end

--- Show what is known about the symbol under the cursor.
function M.show()
    local client = lsp_client.kotlin { bufnr = 0 }
    if not client then
        vim.lsp.buf.hover()
        return
    end
    local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
    local cursor = vim.api.nvim_win_get_cursor(win)
    local function moved()
        return vim.api.nvim_get_current_win() ~= win
            or vim.api.nvim_get_current_buf() ~= buf
            or not vim.deep_equal(vim.api.nvim_win_get_cursor(win), cursor)
    end
    local params = vim.lsp.util.make_position_params(win, client.offset_encoding)
    client:request("textDocument/hover", params, function(_, hover)
        if moved() then
            return
        end
        if hover and hover.contents then
            vim.lsp.buf.hover()
            return
        end
        client:request("textDocument/definition", params, function(_, result)
            result = result or {}
            read_signatures(client, vim.islist(result) and result or { result }, function(signatures)
                if moved() then
                    return
                end
                if #signatures == 0 then
                    vim.notify("No information available", vim.log.levels.INFO)
                    return
                end
                local lines = {}
                for i, signature in ipairs(signatures) do
                    vim.list_extend(lines, i > 1 and { "", "```kotlin" } or { "```kotlin" })
                    vim.list_extend(lines, signature)
                    table.insert(lines, "```")
                end
                vim.lsp.util.open_floating_preview(lines, "markdown", { focus_id = "droid-hover" })
            end)
        end, buf)
    end, buf)
end

return M
