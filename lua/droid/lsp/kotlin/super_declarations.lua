--- Go to Super through kotlin-lsp's `intellij/superDeclarations`, as the
--- reference client superDeclarations.ts does: the declarations the one at
--- the cursor overrides or implements, or the enclosing one's.

local related = require "droid.lsp.kotlin.related_tests"

local M = {}

M.NO_RESULTS = "No super declarations found"

--- The locations of an answer: the targets of its first entry, since the
--- request asks about one position.
---@param result table|nil list of { targets = { { location: lsp.Location, implements: boolean } } }
---@return lsp.Location[]
function M._locations(result)
    local entry = type(result) == "table" and result[1] or nil
    local out = {}
    for _, t in ipairs(type(entry) == "table" and entry.targets or {}) do
        out[#out + 1] = t.location
    end
    return out
end

--- Act on an answer: say so for none, jump for one, pick for several.
---@param result table|nil
---@param offset_encoding string
function M._show(result, offset_encoding)
    local locs = M._locations(result)
    if #locs == 0 then
        vim.notify(M.NO_RESULTS, vim.log.levels.INFO)
        return
    end
    if #locs == 1 then
        vim.lsp.util.show_document(locs[1], offset_encoding, { focus = true })
        return
    end
    vim.ui.select(locs, { prompt = "Super declarations", format_item = related._label }, function(loc)
        if loc then
            vim.lsp.util.show_document(loc, offset_encoding, { focus = true })
        end
    end)
end

--- Ask the server about the declaration at the cursor.
function M.go()
    local client = require("droid.lsp.client").kotlin { bufnr = 0 }
    if not client then
        vim.notify("kotlin_ls is not attached to this buffer", vim.log.levels.WARN)
        return
    end
    local buf = vim.api.nvim_get_current_buf()
    local pos = vim.lsp.util.make_position_params(0, client.offset_encoding)
    local params = { textDocument = pos.textDocument, positions = { pos.position }, enclosing = true }
    local cursor = vim.api.nvim_win_get_cursor(0)
    client:request("intellij/superDeclarations", params, function(err, result)
        if err then
            if err.code == vim.lsp.protocol.ErrorCodes.MethodNotFound then
                vim.notify("Go to Super needs a newer kotlin-lsp", vim.log.levels.WARN)
            elseif err.code ~= vim.lsp.protocol.ErrorCodes.RequestCancelled then
                vim.notify("Go to Super failed: " .. tostring(err.message), vim.log.levels.ERROR)
            end
            return
        end
        -- The answer is for the old cursor. Drop it when the user moved on.
        if vim.api.nvim_get_current_buf() ~= buf or not vim.deep_equal(vim.api.nvim_win_get_cursor(0), cursor) then
            return
        end
        M._show(result, client.offset_encoding)
    end, buf)
end

return M
