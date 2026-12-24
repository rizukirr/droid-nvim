local M = {}

local config = require "droid.config"

local hints_visible = true
local original_set = nil

--- Per-buffer, per-namespace storage of original (unfiltered) diagnostics.
---@type table<number, table<number, vim.Diagnostic[]>>
local stored = {}

--- Build a lookup set of suppressed diagnostic codes for a given filetype.
---@param ft string
---@return table<string|number, true>|nil
local function get_suppressed_codes(ft)
    local cfg = config.get()
    local lang_cfg = ft == "kotlin" and cfg.lsp.kotlin or nil
    if not lang_cfg then
        return nil
    end
    local suppress = lang_cfg.suppress_diagnostics
    if not suppress or #suppress == 0 then
        return nil
    end
    local codes = {}
    for _, code in ipairs(suppress) do
        codes[code] = true
    end
    return codes
end

--- Filter out HINT-severity diagnostics.
---@param diagnostics vim.Diagnostic[]
---@return vim.Diagnostic[]
local function filter_hints(diagnostics)
    return vim.tbl_filter(function(d)
        return d.severity ~= vim.diagnostic.severity.HINT
    end, diagnostics)
end

--- Codes to suppress when the reported function carries one of the given
--- annotations, e.g. `{ FunctionName = { "Composable" } }`.
---@param ft string
---@return table<string|number, string[]>|nil
local function get_annotation_rules(ft)
    local cfg = config.get()
    local lang_cfg = ft == "kotlin" and cfg.lsp.kotlin or nil
    local rules = lang_cfg and lang_cfg.suppress_when_annotated
    if not rules or vim.tbl_isempty(rules) then
        return nil
    end
    return rules
end

--- Whether the declaration reported at `lnum` carries one of `names`.
--- Annotations sit on the lines above a declaration, or inline before it, and a
--- blank line or any other code ends the run.
---@param lines string[] the reported line and up to ten lines above it
---@param names string[]
---@return boolean
local function has_annotation(lines, names)
    for i = #lines, 1, -1 do
        local line = vim.trim(lines[i])
        for _, name in ipairs(names) do
            if line:find("@" .. name, 1, true) then
                return true
            end
        end
        -- The reported line itself may hold the declaration; above it only
        -- annotations and comments keep the run alive.
        if
            i < #lines
            and line ~= ""
            and not line:match "^@"
            and not line:match "^//"
            and not line:match "^%*"
            and not line:match "^/%*"
        then
            return false
        end
    end
    return false
end

--- Filter out diagnostics whose code matches the suppression list.
---@param diagnostics vim.Diagnostic[]
---@param codes table<string|number, true>
---@return vim.Diagnostic[]
local function filter_suppressed(diagnostics, codes)
    return vim.tbl_filter(function(d)
        return not codes[d.code]
    end, diagnostics)
end

--- Apply all active filters to a diagnostic list.
---@param diagnostics vim.Diagnostic[]
---@param ft string
---@param get_lines? fun(first: integer, last: integer): string[] lines of the file, 0-indexed, `last` excluded
---@return vim.Diagnostic[]
local function apply_filters(diagnostics, ft, get_lines)
    local codes = get_suppressed_codes(ft)
    if codes then
        diagnostics = filter_suppressed(diagnostics, codes)
    end
    local rules = get_lines and get_annotation_rules(ft)
    if rules then
        diagnostics = vim.tbl_filter(function(d)
            local names = d.code and rules[d.code]
            return not (names and has_annotation(get_lines(math.max(0, d.lnum - 10), d.lnum + 1), names))
        end, diagnostics)
    end
    if not hints_visible then
        diagnostics = filter_hints(diagnostics)
    end
    return diagnostics
end

---@param bufnr integer
local function lines_of(bufnr)
    return function(first, last)
        return vim.api.nvim_buf_get_lines(bufnr, first, last, false)
    end
end

--- Apply the filters to problems of a Kotlin file that need not be open.
---@generic T: { lnum: integer, code: any, severity: integer }
---@param problems T[]
---@param path string
---@return T[]
function M.filter_file(problems, path)
    local content
    return apply_filters(problems, "kotlin", function(first, last)
        if not content then
            content = vim.fn.filereadable(path) == 1 and vim.fn.readfile(path) or {}
        end
        return vim.list_slice(content, first + 1, last)
    end)
end

--- Refresh diagnostics for all stored buffers using current toggle state.
local function refresh_all()
    for bufnr, namespaces in pairs(stored) do
        if vim.api.nvim_buf_is_valid(bufnr) then
            local ft = vim.bo[bufnr].filetype
            for ns, diags in pairs(namespaces) do
                original_set(ns, bufnr, apply_filters(diags, ft, lines_of(bufnr)))
            end
        else
            stored[bufnr] = nil
        end
    end
end

function M.toggle_hints()
    hints_visible = not hints_visible
    refresh_all()
    vim.notify("droid.nvim: HINT diagnostics " .. (hints_visible and "shown" or "hidden"), vim.log.levels.INFO)
end

function M.setup()
    if original_set then
        return
    end
    original_set = vim.diagnostic.set
    local original_reset = vim.diagnostic.reset

    vim.diagnostic.set = function(ns, bufnr, diagnostics, opts)
        if bufnr == 0 then
            bufnr = vim.api.nvim_get_current_buf()
        end
        -- Only intercept for droid.nvim-managed filetypes
        local ft = vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype or ""
        if ft == "kotlin" or ft == "groovy" then
            -- The filters build new lists, so the unfiltered one can be kept as is.
            stored[bufnr] = stored[bufnr] or {}
            stored[bufnr][ns] = diagnostics
            diagnostics = apply_filters(diagnostics, ft, lines_of(bufnr))
        end
        return original_set(ns, bufnr, diagnostics, opts)
    end

    -- A client that stops resets its diagnostics. Forget them too, or the
    -- next toggle would publish them again.
    vim.diagnostic.reset = function(ns, bufnr)
        if bufnr == 0 then
            bufnr = vim.api.nvim_get_current_buf()
        end
        for b, namespaces in pairs(stored) do
            if bufnr == nil or b == bufnr then
                if ns == nil then
                    stored[b] = nil
                else
                    namespaces[ns] = nil
                end
            end
        end
        return original_reset(ns, bufnr)
    end

    vim.api.nvim_create_autocmd("BufDelete", {
        group = vim.api.nvim_create_augroup("DroidDiagnostics", { clear = true }),
        callback = function(ev)
            stored[ev.buf] = nil
        end,
    })
end

return M
