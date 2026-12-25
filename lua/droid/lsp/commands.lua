--- LSP commands for droid.nvim
--- Provides user commands for Kotlin and Groovy LSP operations

local client = require "droid.lsp.client"

local M = {}

--- Get the appropriate LSP client for the current buffer
---@return vim.lsp.Client|nil client
---@return string|nil lsp_name
local function get_buffer_client()
    local ft = vim.bo.filetype

    if ft == "kotlin" then
        local c = client.kotlin { bufnr = 0 }
        return c, c and "kotlin_ls" or nil
    elseif ft == "groovy" then
        local c = client.groovy { bufnr = 0 }
        return c, c and "groovy_ls" or nil
    end

    -- Fallback: try any droid LSP
    local c = client.first { bufnr = 0 }
    return c, c and c.name or nil
end

--- Completion for the hierarchy commands' single optional argument.
---@param choices string[]
---@return fun(arg_lead: string): string[]
local function complete_from(choices)
    return function(arg_lead)
        return vim.tbl_filter(function(c)
            return c:find(arg_lead, 1, true) == 1
        end, choices)
    end
end

local call_directions = complete_from { "incoming", "outgoing" }
local type_kinds = complete_from { "subtypes", "supertypes" }

local function need_client()
    local c, name = get_buffer_client()
    if not c then
        vim.notify("No LSP attached to current buffer", vim.log.levels.WARN)
    end
    return c, name
end

function M.setup()
    local cmd = vim.api.nvim_create_user_command

    -- Add the missing imports, then organize them all (Kotlin). A name with
    -- several candidates gets none, its quick fix asks which.
    cmd("DroidImports", function()
        local c, name = need_client()
        if not c then
            return
        end

        if name == "kotlin_ls" then
            local buf = vim.api.nvim_get_current_buf()
            local function run(command, what, on_done)
                client.run_command_on("kotlin_ls", command, { vim.uri_from_bufnr(buf) }, function(err)
                    vim.schedule(function()
                        if err then
                            vim.notify(what .. ": " .. tostring(err), vim.log.levels.ERROR)
                        end
                        if on_done then
                            on_done()
                        end
                    end)
                end, buf)
            end
            local function organize()
                run("kotlin.organize.imports", "Organize imports")
            end
            -- kotlin-lsp 271.4960.0 and later.
            local actions = c.server_capabilities.codeActionProvider
            local kinds = type(actions) == "table" and actions.codeActionKinds or {}
            if vim.tbl_contains(kinds, "source.addMissingImports") then
                run("kotlin.add.missing.imports", "Add missing imports", organize)
            else
                organize()
            end
        else
            vim.notify("Organize imports not supported for " .. (name or "unknown LSP"), vim.log.levels.WARN)
        end
    end, {})

    -- Format (uses built-in vim.lsp.buf.format)
    -- Format the buffer, or just the lines a range covers
    cmd("DroidFormat", function(opts)
        local c, name = need_client()
        if not c then
            return
        end
        if opts.range == 0 then
            vim.lsp.buf.format { name = name }
            return
        end
        if not c:supports_method "textDocument/rangeFormatting" then
            vim.notify(c.name .. " cannot format a range; formatting the buffer", vim.log.levels.WARN)
            vim.lsp.buf.format { name = name }
            return
        end
        vim.lsp.buf.format {
            name = name,
            range = {
                start = { opts.line1, 0 },
                ["end"] = { opts.line2, #(vim.fn.getline(opts.line2)) },
            },
        }
    end, { range = true })

    -- Document Symbols
    cmd("DroidSymbols", function()
        if not need_client() then
            return
        end
        vim.lsp.buf.document_symbol()
    end, {})

    -- Workspace Symbols
    cmd("DroidWorkspaceSymbols", function()
        if not need_client() then
            return
        end
        vim.lsp.buf.workspace_symbol ""
    end, {})

    -- References
    cmd("DroidReferences", function()
        if not need_client() then
            return
        end
        vim.lsp.buf.references()
    end, {})

    -- Call Hierarchy: who calls this symbol, or what it calls
    cmd("DroidCallHierarchy", function(opts)
        local c = need_client()
        if not c then
            return
        end
        local direction = opts.fargs[1] or "incoming"
        if direction ~= "incoming" and direction ~= "outgoing" then
            vim.notify("Usage: :DroidCallHierarchy [incoming|outgoing]", vim.log.levels.WARN)
            return
        end
        if not c:supports_method "textDocument/prepareCallHierarchy" then
            vim.notify(c.name .. " has no call hierarchy support", vim.log.levels.WARN)
            return
        end
        if direction == "incoming" then
            vim.lsp.buf.incoming_calls()
        else
            vim.lsp.buf.outgoing_calls()
        end
    end, { nargs = "?", complete = call_directions })

    -- Type Hierarchy: implementations below, or base types above
    cmd("DroidTypeHierarchy", function(opts)
        local c = need_client()
        if not c then
            return
        end
        local kind = opts.fargs[1] or "subtypes"
        if kind ~= "subtypes" and kind ~= "supertypes" then
            vim.notify("Usage: :DroidTypeHierarchy [subtypes|supertypes]", vim.log.levels.WARN)
            return
        end
        if not c:supports_method "textDocument/prepareTypeHierarchy" then
            vim.notify(c.name .. " has no type hierarchy support", vim.log.levels.WARN)
            return
        end
        vim.lsp.buf.typehierarchy(kind)
    end, { nargs = "?", complete = type_kinds })

    -- Rename the current file, fixing the class name and every import of it
    cmd("DroidRenameFile", function(opts)
        local c = need_client()
        if not c then
            return
        end
        local old = vim.api.nvim_buf_get_name(0)
        if old == "" then
            vim.notify("Buffer has no file to rename", vim.log.levels.WARN)
            return
        end
        local new = opts.args
        if new == "" then
            new = vim.fn.input { prompt = "Rename to: ", default = old, completion = "file" }
            if new == "" or new == old then
                return
            end
        end
        -- A bare name means the same directory, matching :saveas.
        if not new:find "/" then
            new = vim.fs.joinpath(vim.fs.dirname(old), new)
        end
        require("droid.lsp.file_ops").rename(old, new)
    end, { nargs = "?", complete = "file" })

    -- Rename
    cmd("DroidRename", function()
        if not need_client() then
            return
        end
        vim.lsp.buf.rename()
    end, {})

    -- Code Action
    cmd("DroidCodeAction", function()
        if not need_client() then
            return
        end
        vim.lsp.buf.code_action()
    end, {})

    -- Quick Fix (diagnostics on current line)
    cmd("DroidQuickFix", function()
        if not need_client() then
            return
        end
        local row = vim.api.nvim_win_get_cursor(0)[1] - 1
        vim.lsp.buf.code_action {
            context = {
                only = { "quickfix" },
                diagnostics = vim.diagnostic.get(0, { lnum = row }),
            },
        }
    end, {})

    -- Toggle Inlay Hints
    cmd("DroidInlayHintsToggle", function()
        local bufnr = vim.api.nvim_get_current_buf()
        local enabled = vim.lsp.inlay_hint.is_enabled { bufnr = bufnr }
        vim.lsp.inlay_hint.enable(not enabled, { bufnr = bufnr })
        vim.notify("droid.nvim: inlay hints " .. (not enabled and "enabled" or "disabled"), vim.log.levels.INFO)
    end, {})

    -- Toggle HINT-severity diagnostics
    cmd("DroidHintsToggle", function()
        require("droid.lsp.diagnostics").toggle_hints()
    end, {})

    -- Jump between a test and the code it tests (Kotlin LSP specific)
    cmd("DroidGoToTest", function()
        require("droid.lsp.kotlin.related_tests").go()
    end, {})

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

    -- Jump to the declaration the one at the cursor overrides or implements (Kotlin LSP specific)
    cmd("DroidHover", function()
        require("droid.lsp.kotlin.hover").show()
    end, { desc = "Show the signature and documentation of the symbol" })

    cmd("DroidGoToSuper", function()
        require("droid.lsp.kotlin.super_declarations").go()
    end, {})

    -- Dump the threads of the current nvim-dap session (Kotlin debug adapter)
    cmd("DroidThreadDump", function()
        require("droid.lsp.dap").thread_dump()
    end, {})

    -- Export Workspace (Kotlin LSP specific)
    cmd("DroidExportWorkspace", function()
        local c = client.kotlin { bufnr = 0 }
        if not c then
            vim.notify("kotlin_ls not attached (required for workspace export)", vim.log.levels.WARN)
            return
        end
        local dir = vim.fn.getcwd()
        client.run_command_on("kotlin_ls", "exportWorkspace", { dir }, function(err, result)
            vim.schedule(function()
                if err then
                    vim.notify("Export failed: " .. tostring(err), vim.log.levels.ERROR)
                    return
                end
                if not result or result == vim.NIL then
                    -- kotlin-lsp writes <dir>/workspace.json and returns null.
                    local file = dir .. "/workspace.json"
                    if vim.fn.filereadable(file) == 1 then
                        vim.cmd.edit(vim.fn.fnameescape(file))
                    else
                        vim.notify("Export finished but " .. file .. " was not found", vim.log.levels.WARN)
                    end
                    return
                end
                vim.cmd "enew"
                local buf = vim.api.nvim_get_current_buf()
                local text = type(result) == "string" and result or vim.json.encode(result)
                vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
                vim.bo[buf].filetype = "json"
                vim.bo[buf].buftype = "nofile"
                vim.bo[buf].modified = false
            end)
        end)
    end, {})

    -- Open the Kotlin LSP project-sync log
    cmd("DroidLspLog", function()
        require("droid.lsp.kotlin.sync").open_log()
    end, {})

    -- Manually reload the Kotlin LSP workspace (re-import the project model)
    cmd("DroidLspRefresh", function()
        require("droid.lsp.kotlin.sync").reload()
    end, {})
end

return M
