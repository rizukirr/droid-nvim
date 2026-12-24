--- :DroidDeclaration and :DroidUsages: find a symbol across the project's
--- modules, by the cursor or by name, with kotlin-lsp. Android resources come
--- from the project's files instead.

local lsp_client = require "droid.lsp.client"
local resources = require "droid.resources"

local M = {}

---@param title string
---@param items table[]
local function to_quickfix(title, items)
    vim.fn.setqflist({}, " ", { title = title, items = items })
    vim.cmd "botright copen"
end

---@param item table
local function jump(item)
    vim.cmd "normal! m'" -- so <C-o> comes back
    vim.cmd.edit(vim.fn.fnameescape(item.filename))
    vim.api.nvim_win_set_cursor(0, { item.lnum, 0 })
    vim.cmd "normal! ^"
end

---@param symbol string
---@param what string
local function nothing_found(symbol, what)
    local hint = require("droid.lsp.kotlin.sync").is_importing()
            and ". kotlin-lsp is still importing the project, try again once it is done"
        or ""
    vim.notify(("No %s of %s found%s"):format(what, symbol, hint), vim.log.levels.WARN)
end

---@param client vim.lsp.Client
---@param method string
---@param params table
---@param callback fun(result: table)
local function request(client, method, params, callback)
    client:request(method, params, function(err, result)
        if err then
            vim.notify(("kotlin-lsp: %s"):format(err.message or vim.inspect(err)), vim.log.levels.ERROR)
            return
        end
        callback(result or {})
    end)
end

---@param result table one location, or a list of locations or links
---@return table[] locations
local function to_locations(result)
    local list = (result.uri or result.targetUri) and { result } or result
    return vim.tbl_map(function(l)
        return { uri = l.uri or l.targetUri, range = l.range or l.targetSelectionRange }
    end, list)
end

--- Where the name stands in a declaration. A declaration's range starts at its
--- first annotation or modifier.
---@param location table
---@param name string
---@param encoding string
---@return table position
function M._name_position(location, name, encoding)
    local start = location.range.start
    local path = vim.uri_to_fname(location.uri)
    if vim.fn.filereadable(path) == 0 then
        return start
    end
    local buf = vim.fn.bufnr(vim.fn.fnameescape(path))
    local lines
    if buf > 0 and vim.api.nvim_buf_is_loaded(buf) then
        lines = vim.api.nvim_buf_get_lines(buf, start.line, location.range["end"].line + 1, false)
    else
        lines = vim.list_slice(vim.fn.readfile(path), start.line + 1, location.range["end"].line + 1)
    end
    local pattern = "%f[%w_]" .. vim.pesc(name) .. "%f[^%w_]"
    for i, line in ipairs(lines) do
        local from = i == 1 and vim.str_byteindex(line, encoding, start.character, false) + 1 or 1
        local at = line:find(pattern, from)
        if at then
            return { line = start.line + i - 1, character = vim.str_utfindex(line, encoding, at - 1) }
        end
    end
    return start
end

--- The project's declarations of a name. `Outer.name` keeps those inside Outer.
---@param client vim.lsp.Client
---@param symbol string
---@param callback fun(found: { location: table, name: string, container: string }[])
local function by_name(client, symbol, callback)
    local container, name = symbol:match "^(.*)[.#]([^.#]+)$"
    name = name or symbol
    request(client, "workspace/symbol", { query = name }, function(result)
        local found = {}
        for _, s in ipairs(result) do
            local inside = type(s.containerName) == "string" and s.containerName or ""
            local bare = s.name:match "^[^(<:]+"
            local fits = not container or inside == container or vim.endswith(inside, "." .. container)
            if vim.trim(bare or "") == name and fits and s.location.range then
                table.insert(found, { location = s.location, name = name, container = inside })
            end
        end
        callback(found)
    end)
end

--- Look for a resource or a Kotlin symbol.
---@param symbol string|nil the typed name, else what is under the cursor
---@param on_resource fun(root: string, resource: droid.Resource, label: string)
---@param on_cursor fun(client: vim.lsp.Client, params: table, label: string)
---@param on_name fun(client: vim.lsp.Client, symbol: string)
local function find(symbol, on_resource, on_cursor, on_name)
    symbol = symbol and vim.trim(symbol) or ""
    local typed = symbol ~= ""
    local resource
    if typed then
        resource = resources.at(symbol)
    else
        resource = resources.at_cursor()
    end
    if resource then
        local root = vim.fs.root(0, { "settings.gradle.kts", "settings.gradle" })
            or require("droid.android").find_project_root()
            or vim.fn.getcwd()
        on_resource(root, resource, ("R.%s.%s"):format(resource.type, resource.name))
        return
    end
    if not typed then
        local ok, word = pcall(vim.fn.expand, "<cword>") -- E348 on a blank line
        if not ok or word == "" then
            vim.notify("No symbol under the cursor", vim.log.levels.WARN)
            return
        end
        symbol = word
    end
    local attached = lsp_client.kotlin { bufnr = 0 }
    local client = attached or lsp_client.kotlin()
    if not client then
        vim.notify("kotlin-lsp is not running. Open a Kotlin file of the project first", vim.log.levels.WARN)
        return
    end
    if attached and not typed then
        on_cursor(client, vim.lsp.util.make_position_params(0, client.offset_encoding), symbol)
    else
        on_name(client, symbol)
    end
end

--- Jump to where a symbol is declared. Several declarations go to the quickfix
--- list.
---@param symbol? string defaults to what is under the cursor
function M.declaration(symbol)
    local function show(client, label, locations)
        if #locations == 0 then
            nothing_found(label, "declaration")
        elseif #locations == 1 then
            vim.lsp.util.show_document(locations[1], client.offset_encoding, { focus = true })
        else
            to_quickfix("Declarations of " .. label, vim.lsp.util.locations_to_items(locations, client.offset_encoding))
        end
    end
    find(symbol, function(root, resource, label)
        local items = resources.declarations(root, resource)
        if #items == 0 then
            vim.notify("No declaration of " .. label .. " found", vim.log.levels.WARN)
        elseif #items == 1 then
            jump(items[1])
        else
            to_quickfix("Declarations of " .. label, items)
        end
    end, function(client, params, label)
        request(client, "textDocument/definition", params, function(result)
            show(client, label, to_locations(result))
        end)
    end, function(client, name)
        by_name(client, name, function(found)
            show(
                client,
                name,
                vim.tbl_map(function(s)
                    return {
                        uri = s.location.uri,
                        range = {
                            start = M._name_position(s.location, s.name, client.offset_encoding),
                            ["end"] = s.location.range["end"],
                        },
                    }
                end, found)
            )
        end)
    end)
end

--- List every place a symbol is used in the quickfix list.
---@param symbol? string defaults to what is under the cursor
function M.usages(symbol)
    local function references(client, params, label)
        params.context = { includeDeclaration = false }
        request(client, "textDocument/references", params, function(result)
            if #result == 0 then
                nothing_found(label, "usages")
                return
            end
            to_quickfix("Usages of " .. label, vim.lsp.util.locations_to_items(result, client.offset_encoding))
        end)
    end
    find(
        symbol,
        function(root, resource, label)
            local items = resources.usages(root, resource)
            if #items == 0 then
                vim.notify("No usages of " .. label .. " found", vim.log.levels.WARN)
                return
            end
            to_quickfix("Usages of " .. label, items)
        end,
        references,
        function(client, name)
            by_name(client, name, function(found)
                local function of(s)
                    if s then
                        references(client, {
                            textDocument = { uri = s.location.uri },
                            position = M._name_position(s.location, s.name, client.offset_encoding),
                        }, name)
                    end
                end
                if #found == 0 then
                    nothing_found(name, "declaration")
                elseif #found == 1 then
                    of(found[1])
                else
                    vim.ui.select(found, {
                        prompt = ("Usages of which %s?"):format(name),
                        format_item = function(s)
                            local file = vim.fn.fnamemodify(vim.uri_to_fname(s.location.uri), ":.")
                            local where = ("%s:%d"):format(file, s.location.range.start.line + 1)
                            return s.container ~= "" and ("%s  %s"):format(s.container, where) or where
                        end,
                    }, of)
                end
            end)
        end
    )
end

return M
