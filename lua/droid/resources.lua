--- Find Android resources, such as R.drawable.icon or @string/title, in the
--- project's files. kotlin-lsp does not resolve them.

local M = {}

--- Values tags whose resource type has another name.
local TAG_TYPES = { ["string-array"] = "array", ["integer-array"] = "array", ["declare-styleable"] = "styleable" }

---@class droid.Resource
---@field type string e.g. "drawable"
---@field name string as in the R class, so with `_` for `.`

---@param name string
---@return string
local function field(name)
    return (name:gsub("[.-]", "_"))
end

--- The resource references in a line, with the columns they cover.
---@param line string
---@return { type: string, name: string, first: integer, last: integer, declares: boolean }[]
local function references(line)
    local found = {}
    for first, class, kind, name, stop in line:gmatch "()([%w_.]*R)%.(%l+)%.([%w_]+)()" do
        if class ~= "android.R" then
            table.insert(found, { type = kind, name = name, first = first, last = stop - 1, declares = false })
        end
    end
    -- `@android:string/ok` has a colon, so it does not match.
    for first, plus, kind, name, stop in line:gmatch "()@(%+?)(%l+)/([%w_.]+)()" do
        table.insert(found, { type = kind, name = field(name), first = first, last = stop - 1, declares = plus == "+" })
    end
    return found
end

--- The resource a values file declares in a line.
---@param line string
---@return droid.Resource|nil
local function declared(line)
    local tag, attributes = line:match "<([%l-]+)%s+([^>]*)"
    local name = attributes and (" " .. attributes):match '%sname%s*=%s*"([^"]+)"'
    if not name then
        return nil
    end
    local kind = tag == "item" and attributes:match 'type%s*=%s*"(%l+)"' or TAG_TYPES[tag] or tag
    return { type = kind, name = field(name) }
end

--- The resource named in `text`, at a column when one is given.
---@param text string
---@param col? integer 1-based
---@return droid.Resource|nil
function M.at(text, col)
    for _, ref in ipairs(references(text)) do
        if not col or (ref.first <= col and col <= ref.last) then
            return { type = ref.type, name = ref.name }
        end
    end
end

--- The resource under the cursor. In a values file that is also the one the
--- line declares.
---@return droid.Resource|nil
function M.at_cursor()
    local line = vim.api.nvim_get_current_line()
    local found = M.at(line, vim.api.nvim_win_get_cursor(0)[2] + 1)
    if not found and vim.api.nvim_buf_get_name(0):gsub("\\", "/"):match "/res/values[^/]*/[^/]+%.xml$" then
        found = declared(line)
    end
    return found
end

--- The project's files, without build outputs and hidden folders.
---@param root string
---@param extensions table<string, true>
---@return fun(): string|nil
local function files(root, extensions)
    local dir = vim.fs.dir(root, {
        depth = math.huge,
        skip = function(path)
            local name = vim.fs.basename(path)
            return name ~= "build" and name:sub(1, 1) ~= "."
        end,
    })
    return function()
        for rel, kind in dir do
            if kind == "file" and (not next(extensions) or extensions[rel:match "%.(%w+)$" or ""]) then
                return vim.fs.joinpath(root, rel)
            end
        end
    end
end

---@param path string
---@param on_line fun(line: string, lnum: integer)
local function each_line(path, on_line)
    local file = io.open(path, "r")
    if not file then
        return
    end
    local lnum = 0
    for line in file:lines() do
        lnum = lnum + 1
        on_line(line, lnum)
    end
    file:close()
end

--- Where a resource is declared: its files, or its entries in values files.
--- The ones without a qualifier, such as values/ before values-de/, go first.
---@param root string
---@param resource droid.Resource
---@return table[] quickfix items
function M.declarations(root, resource)
    local items = {}
    for path in files(root, {}) do
        local folder, name = path:gsub("\\", "/"):match "/res/([^/]+)/([^/]+)$"
        local kind = folder and folder:match "^[^-]+"
        local function add(line, lnum)
            table.insert(
                items,
                { filename = path, lnum = lnum, col = line:find "%S" or 1, text = vim.trim(line), folder = folder }
            )
        end
        if kind == resource.type and name:match "^[^.]+" == resource.name then
            add(name, 1)
        elseif kind == "values" and name:match "%.xml$" then
            each_line(path, function(line, lnum)
                local entry = declared(line)
                if entry and entry.type == resource.type and entry.name == resource.name then
                    add(line, lnum)
                end
            end)
        elseif kind and resource.type == "id" and name:match "%.xml$" then
            each_line(path, function(line, lnum)
                for _, ref in ipairs(references(line)) do
                    if ref.declares and ref.name == resource.name then
                        add(line, lnum)
                    end
                end
            end)
        end
    end
    table.sort(items, function(a, b)
        local qualified_a, qualified_b = a.folder:find "-" ~= nil, b.folder:find "-" ~= nil
        if qualified_a ~= qualified_b then
            return qualified_b
        end
        return a.filename == b.filename and a.lnum < b.lnum or a.filename < b.filename
    end)
    for _, item in ipairs(items) do
        item.folder = nil
    end
    return items
end

--- Where a resource is used, in code and in XML.
--- vibekit: by name only, so two modules with a resource of the same name share
--- their usages, and a style's `parent` without `@style/` is not seen.
---@param root string
---@param resource droid.Resource
---@return table[] quickfix items
function M.usages(root, resource)
    local items = {}
    for path in files(root, { kt = true, java = true, xml = true }) do
        each_line(path, function(line, lnum)
            for _, ref in ipairs(references(line)) do
                if not ref.declares and ref.type == resource.type and ref.name == resource.name then
                    table.insert(items, { filename = path, lnum = lnum, col = ref.first, text = vim.trim(line) })
                end
            end
        end)
    end
    table.sort(items, function(a, b)
        if a.filename ~= b.filename then
            return a.filename < b.filename
        end
        return a.lnum == b.lnum and a.col < b.col or a.lnum < b.lnum
    end)
    return items
end

return M
