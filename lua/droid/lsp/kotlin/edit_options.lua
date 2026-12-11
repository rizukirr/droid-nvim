--- kotlin-lsp's `intellij/editOptions` request: a form for the options of a
--- fix or an inspection, which the reference client editOptions.ts shows in a
--- webview. Here it is a menu of fields, each edited with vim.ui prompts.
--- Neovim runs a server request in a coroutine, so the prompts can wait for
--- the user before the answer goes back.

local M = {}

local unpack = unpack or table.unpack

--- Text without HTML tags, trimmed, and without a trailing colon: the menu
--- adds its own after a label, and the server's prefixes such as "Pattern:"
--- carry one.
---@param s any
---@return string
local function plain(s)
    if type(s) ~= "string" then
        return ""
    end
    return (vim.trim((s:gsub("<[^>]*>", ""))):gsub(":$", ""))
end

--- Call `start(callback)` and wait for the callback, yielding the running
--- coroutine when the callback comes later.
local function await(start)
    local co = coroutine.running()
    local out, waiting = nil, false
    start(function(...)
        out = { ... }
        if waiting then
            coroutine.resume(co)
        end
    end)
    if out == nil then
        waiting = true
        coroutine.yield()
    end
    return unpack(out)
end

local function select(items, opts)
    return await(function(cb)
        vim.ui.select(items, opts, cb)
    end)
end

local function input(opts)
    return await(function(cb)
        vim.ui.input(opts, cb)
    end)
end

--- The editable fields of a form, in order. Containers are flattened, the
--- radio buttons of one bindId become one field, and text-only components
--- (separator, settingLink) are skipped.
---@param components table[]|nil
---@return table[]
function M._fields(components)
    local fields, radios = {}, {}
    local function walk(list)
        for _, c in ipairs(type(list) == "table" and list or {}) do
            -- A checkboxPanel holds checkboxes without a kind.
            local kind = c.kind or "checkbox"
            if kind == "radioButton" then
                local f = radios[c.bindId]
                if not f then
                    f = { kind = "radio", bindId = c.bindId, options = {} }
                    radios[c.bindId] = f
                    fields[#fields + 1] = f
                end
                f.options[#f.options + 1] = { key = c.key, label = plain(c.label) }
                walk(c.children)
            elseif kind == "group" or kind == "horizontalStack" then
                walk(c.children)
            elseif kind == "tabSet" then
                for _, tab in ipairs(c.tabs or {}) do
                    walk(tab.children)
                end
            elseif kind == "checkboxPanel" then
                walk(c.checkboxes)
            elseif kind == "table" then
                fields[#fields + 1] = { kind = "table", label = plain(c.label), columns = c.columns or {} }
            elseif kind ~= "separator" and kind ~= "settingLink" then
                local label = plain(c.label)
                if label == "" then
                    label = plain(c.prefix)
                end
                if label == "" then
                    label = plain(c.suffix)
                end
                if label == "" then
                    label = tostring(c.bindId)
                end
                fields[#fields + 1] = vim.tbl_extend("force", c, { kind = kind, label = label })
                walk(c.children)
            end
        end
    end
    walk(components)
    for _, f in pairs(radios) do
        f.label = table.concat(
            vim.tbl_map(function(o)
                return o.label
            end, f.options),
            " / "
        )
    end
    return fields
end

--- The rows of a table field: one list of cell strings per row. A missing or
--- null cell reads as "".
---@param field table
---@param values table
---@return string[][]
function M._rows(field, values)
    local rows, n = {}, 0
    for _, col in ipairs(field.columns) do
        local cells = values[col.bindId]
        n = math.max(n, type(cells) == "table" and #cells or 0)
    end
    for r = 1, n do
        local row = {}
        for i, col in ipairs(field.columns) do
            local cells = values[col.bindId]
            local cell = type(cells) == "table" and cells[r] or nil
            row[i] = (cell == nil or cell == vim.NIL) and "" or tostring(cell)
        end
        rows[r] = row
    end
    return rows
end

--- Write rows back as one list per column, dropping rows whose cells are all
--- blank, as the reference client does.
---@param field table
---@param values table
---@param rows string[][]
function M._set_rows(field, values, rows)
    for i, col in ipairs(field.columns) do
        local cells = {}
        for _, row in ipairs(rows) do
            if vim.trim(table.concat(row)) ~= "" then
                cells[#cells + 1] = row[i] or ""
            end
        end
        values[col.bindId] = cells
    end
end

--- The current value of a field as menu text.
---@param field table
---@param values table
---@return string
function M._show_value(field, values)
    local v = field.bindId and values[field.bindId]
    if field.kind == "checkbox" then
        return v == true and "[x]" or "[ ]"
    elseif field.kind == "radio" or field.kind == "dropdown" then
        for _, o in ipairs(field.options or {}) do
            if o.key == v then
                return plain(o.label)
            end
        end
    elseif field.kind == "table" then
        return ("%d rows"):format(#M._rows(field, values))
    elseif field.kind == "multiSelector" then
        return ("%d selected"):format(type(v) == "table" and #v or 0)
    elseif field.kind == "stringList" then
        return table.concat(type(v) == "table" and v or {}, ", ")
    end
    if v == nil or v == vim.NIL then
        return ""
    end
    return tostring(v)
end

--- Ask for a new value of one field and store it in `values`.
---@param field table
---@param values table
function M._edit(field, values)
    local id = field.bindId
    local v = id and values[id]
    local kind = field.kind
    if kind == "checkbox" then
        values[id] = v ~= true
    elseif kind == "radio" or kind == "dropdown" then
        local o = select(field.options or {}, {
            prompt = field.label,
            format_item = function(o)
                return plain(o.label)
            end,
        })
        if o then
            values[id] = o.key
        end
    elseif kind == "number" then
        local s = input { prompt = field.label .. ": ", default = M._show_value(field, values) }
        if s then
            -- A value that is no number goes as typed, and the server says why.
            values[id] = tonumber(s) or s
        end
    elseif kind == "stringList" then
        -- vibekit: comma-separated, so an item cannot hold a comma. A buffer editor lifts that.
        local s = input { prompt = field.label .. " (comma-separated): ", default = M._show_value(field, values) }
        if s then
            values[id] = vim.tbl_filter(function(x)
                return x ~= ""
            end, vim.tbl_map(vim.trim, vim.split(s, ",", { plain = true })))
        end
    elseif kind == "multiSelector" then
        local chosen = {}
        for _, i in ipairs(type(v) == "table" and v or {}) do
            chosen[i] = true
        end
        local done = { done = true }
        while true do
            local items = { done }
            for i, el in ipairs(field.elements or {}) do
                items[#items + 1] = { index = i - 1, text = plain(el.text) }
            end
            local pick = select(items, {
                prompt = field.label,
                format_item = function(it)
                    if it.done then
                        return "Done"
                    end
                    return (chosen[it.index] and "[x] " or "[ ] ") .. it.text
                end,
            })
            if not pick or pick.done then
                break
            end
            if field.multiple then
                chosen[pick.index] = not chosen[pick.index] or nil
            else
                chosen = { [pick.index] = true }
            end
        end
        local list = vim.tbl_keys(chosen)
        table.sort(list)
        values[id] = list
    elseif kind == "table" then
        local rows = M._rows(field, values)
        local names = table.concat(
            vim.tbl_map(function(c)
                return plain(c.name)
            end, field.columns),
            " | "
        )
        while true do
            local items = { { done = true }, { add = true } }
            for r, row in ipairs(rows) do
                items[#items + 1] = { row = r, text = table.concat(row, " | ") }
            end
            local pick = select(items, {
                prompt = field.label .. " (" .. names .. ")",
                format_item = function(it)
                    return it.done and "Done" or it.add and "Add row" or it.text
                end,
            })
            if not pick or pick.done then
                break
            end
            local r = pick.row or #rows + 1
            -- vibekit: cells split on "|", so a cell cannot hold one. A buffer editor lifts that.
            local s = input {
                prompt = names .. " (empty deletes): ",
                default = rows[r] and table.concat(rows[r], " | ") or "",
            }
            if s then
                if vim.trim(s) == "" then
                    if rows[r] then
                        table.remove(rows, r)
                    end
                else
                    rows[r] = vim.tbl_map(vim.trim, vim.split(s, "|", { plain = true }))
                end
            end
        end
        M._set_rows(field, values, rows)
    else
        local s = input { prompt = field.label .. ": ", default = M._show_value(field, values) }
        if s then
            values[id] = s
        end
    end
end

--- Run the form. Answers `{ values = ... }` on apply, and an empty object on
--- cancel, which the server reads as "change nothing".
---@param params table EditOptionsParams
---@return table
function M.run(params)
    local fields = M._fields(params.components)
    local values = type(params.values) == "table" and vim.deepcopy(params.values) or {}
    local errors = type(params.errors) == "table" and params.errors or {}
    local apply = { apply = true, label = plain(params.okLabel) ~= "" and plain(params.okLabel) or "OK" }
    local cancel = { cancel = true, label = plain(params.cancelLabel) ~= "" and plain(params.cancelLabel) or "Cancel" }
    local function error_of(f)
        if f.bindId and errors[f.bindId] then
            return errors[f.bindId]
        end
        for _, col in ipairs(f.columns or {}) do
            if errors[col.bindId] then
                return errors[col.bindId]
            end
        end
    end
    while true do
        local items = { apply }
        vim.list_extend(items, fields)
        items[#items + 1] = cancel
        local pick = select(items, {
            prompt = plain(params.title),
            format_item = function(it)
                if it.apply or it.cancel then
                    return it.label
                end
                local text = it.label .. ": " .. M._show_value(it, values)
                local err = error_of(it)
                return err and (text .. "  ! " .. plain(err)) or text
            end,
        })
        if not pick or pick.cancel then
            return vim.empty_dict()
        end
        if pick.apply then
            return { values = next(values) and values or vim.empty_dict() }
        end
        M._edit(pick, values)
    end
end

--- Handler for `vim.lsp.config`.
function M.handler(_, params)
    return M.run(params or {})
end

return M
