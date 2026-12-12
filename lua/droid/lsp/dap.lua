--- DAP helper for droid.nvim.
--- Ships adapters and configurations. It requires nvim-dap only in
--- `run_main`, when a Run or Debug lens runs. Users wire it into their own
--- nvim-dap config:
---   local droid_dap = require "droid.lsp.dap"
---   for type, adapter in pairs(droid_dap.adapters()) do
---     dap.adapters[type] = adapter
---   end
---   dap.configurations.kotlin = droid_dap.default_configs()
--- Mirrors the reference client dap.ts: the server resolves the module, class
--- path and Java of a launch itself, in the one `launch` request, so the
--- client only puts the configuration into the adapter's vocabulary.

local lsp_client = require "droid.lsp.client"

local M = {}

M.JVM = "intellij_jvm"
M.GRADLE = "intellij_gradle"
--- The name intellij_jvm used to have. Still accepted, resolves like intellij_jvm.
M.LEGACY = "intellij_debugger"

--- The build tool each configuration type asks the server for.
local TOOL_BY_TYPE = {
    [M.JVM] = "java",
    [M.LEGACY] = "java",
    [M.GRADLE] = "gradle",
}

--- Variables of an env file: KEY=VALUE lines, `#` comments, optional
--- `export ` prefix and matching quotes around the value.
---@param path string
---@return table<string, string>|nil vars, string|nil err
function M._read_env_file(path)
    local f = io.open(path, "r")
    if not f then
        return nil, "cannot read " .. path
    end
    local vars = {}
    for line in f:lines() do
        local key, value = line:match "^%s*export%s+([%w_]+)%s*=%s*(.-)%s*$"
        if not key then
            key, value = line:match "^%s*([%w_]+)%s*=%s*(.-)%s*$"
        end
        if key then
            local quoted = value:match '^"(.*)"$' or value:match "^'(.*)'$"
            vars[key] = quoted or value:gsub("%s+#.*$", "")
        end
    end
    f:close()
    return vars
end

--- The configuration in the adapter's vocabulary, as dap.ts toLaunchArguments
--- and resolveDebugConfigurationWithSubstitutedVariables build it.
---@param config table
---@param root string workspace root, for relative paths
---@return table|nil config, string|nil err
function M._launch_arguments(config, root)
    if config.request ~= "launch" then
        return config
    end
    if not config.mainClass or config.mainClass == "" then
        return nil, ("the %s configuration needs 'mainClass'"):format(config.type)
    end
    local out = vim.deepcopy(config)

    local function absolute(p)
        if p:sub(1, 1) == "/" or p:match "^%a:[/\\]" then
            return p
        end
        return vim.fs.joinpath(root, p)
    end
    if out.cwd then
        out.cwd = absolute(out.cwd)
    end
    if out.file then
        out.file = absolute(out.file)
    end
    if out.envFile then
        local vars, err = M._read_env_file(absolute(out.envFile))
        if not vars then
            return nil, err
        end
        out.env = vim.tbl_extend("force", vars, out.env or {})
        out.envFile = nil
    end

    out.tool = out.tool or TOOL_BY_TYPE[out.type]
    if out.type == M.GRADLE then
        out.toolArgs = out.gradleArgs
    end
    -- The server runs the program and streams its output as DAP `output`
    -- events, which nvim-dap shows in its REPL and console.
    out.console = out.console or "internalConsole"
    return out
end

--- Returns an nvim-dap adapter (function form) that starts the debug server
--- through the attached kotlin_ls and connects over the returned port. One
--- server speaks every configuration type.
---@return fun(callback:fun(adapter:table), config:table)
function M.adapter()
    return function(callback, config)
        local client = lsp_client.kotlin()
        if not client then
            -- nvim-dap has no clean abort for a function adapter, so it stays
            -- "starting" until the user cancels.
            vim.notify("droid dap: kotlin_ls is not attached", vim.log.levels.ERROR)
            return
        end
        local root = client.root_dir or vim.fn.getcwd()
        client:request(
            "workspace/executeCommand",
            { command = "start_debug_server", arguments = { vim.uri_from_fname(root) } },
            function(err, res)
                local port = not err and tonumber(type(res) == "table" and (res.port or res.result) or res)
                if not port then
                    vim.schedule(function()
                        local detail = err and (": " .. tostring(err.message or err)) or ": no usable port"
                        vim.notify("droid dap: start_debug_server failed" .. detail, vim.log.levels.ERROR)
                    end)
                    return
                end
                callback {
                    type = "server",
                    -- Sent as the DAP adapterID. The server picks its debugger
                    -- by it and rejects nvim-dap's default "nvim-dap".
                    id = config.type,
                    host = "127.0.0.1",
                    port = port,
                    enrich_config = function(launch, on_config)
                        local resolved, e = M._launch_arguments(launch, root)
                        if not resolved then
                            vim.notify("droid dap: " .. e, vim.log.levels.ERROR)
                            return
                        end
                        on_config(resolved)
                    end,
                }
            end
        )
    end
end

--- One adapter per configuration type, ready for `dap.adapters`.
---@return table<string, function>
function M.adapters()
    local adapter = M.adapter()
    return { [M.JVM] = adapter, [M.GRADLE] = adapter, [M.LEGACY] = adapter }
end

--- Default nvim-dap launch configurations for Kotlin. `file` is the current
--- buffer, which tells the server which module owns the main class.
---@return table[]
function M.default_configs()
    local function main_class()
        return vim.fn.input "Main class (fully-qualified): "
    end
    return {
        {
            type = M.JVM,
            request = "launch",
            name = "Kotlin: launch main class",
            mainClass = main_class,
            file = "${file}",
        },
        {
            type = M.GRADLE,
            request = "launch",
            name = "Kotlin: launch main class through Gradle",
            mainClass = main_class,
            file = "${file}",
        },
    }
end

--- The launch configuration of a Run or Debug lens, as the reference client
--- dap.ts runMainFromLens builds it.
---@param args { mainClass: string, uri?: string, noDebug?: boolean, tool?: string }
---@return table
function M._run_main_config(args)
    local config = {
        type = args.tool == "gradle" and M.GRADLE or M.JVM,
        request = "launch",
        name = args.mainClass:match "[^.]+$" or "Run main",
        mainClass = args.mainClass,
        noDebug = args.noDebug == true,
    }
    if type(args.uri) == "string" then
        config.file = vim.uri_to_fname(args.uri)
    end
    -- The tool as the server named it, so the server knows the lens asked for it.
    if type(args.tool) == "string" then
        config.tool = args.tool
    end
    return config
end

--- The `intellij.jvm.runMain` command of a Run or Debug lens.
---@param command lsp.Command
function M.run_main(command)
    local args = command.arguments and command.arguments[1]
    if type(args) ~= "table" or type(args.mainClass) ~= "string" then
        return
    end
    local ok, dap = pcall(require, "dap")
    if not ok then
        vim.notify("droid.nvim: Run and Debug lenses need nvim-dap", vim.log.levels.WARN)
        return
    end
    local config = M._run_main_config(args)
    if not dap.adapters[config.type] then
        dap.adapters[config.type] = M.adapter()
    end
    dap.run(config)
end

--- The lines of an `intellij/threadDump` answer.
---@param body table|nil
---@return string[]|nil lines, string|nil err
function M._thread_dump_lines(body)
    local text = type(body) == "table" and body.text or nil
    if type(text) ~= "string" then
        return nil, "the debug adapter sent no thread dump"
    end
    return vim.split(text, "\r?\n")
end

--- End droid's nvim-dap sessions and the programs they run, before the
--- kotlin server they talk to goes away: a program Gradle started keeps
--- running when the server stops under it. Uses nvim-dap only when it is
--- already loaded.
---@param timeout_ms integer how long to wait for the answers
function M.end_sessions(timeout_ms)
    local dap = package.loaded.dap
    if type(dap) ~= "table" or type(dap.sessions) ~= "function" then
        return
    end
    local pending = 0
    for _, session in pairs(dap.sessions()) do
        if TOOL_BY_TYPE[(session.config or {}).type] and not session.closed then
            pending = pending + 1
            session:request("disconnect", { terminateDebuggee = true }, function()
                pending = pending - 1
            end)
        end
    end
    if pending > 0 then
        vim.wait(timeout_ms, function()
            return pending == 0
        end, 20)
    end
end

--- Dump the threads of the current nvim-dap session into a scratch buffer,
--- as the reference client threadDump.ts does. The server answers whether
--- the program is paused or running.
function M.thread_dump()
    local ok, dap = pcall(require, "dap")
    if not ok then
        vim.notify("droid.nvim: thread dumps need nvim-dap", vim.log.levels.WARN)
        return
    end
    local session = dap.session()
    if not session then
        vim.notify("droid.nvim: no debug session", vim.log.levels.WARN)
        return
    end
    if not (session.capabilities or {}).supportsThreadDumpRequest then
        vim.notify("droid.nvim: this debug session cannot dump its threads", vim.log.levels.WARN)
        return
    end
    session:request("intellij/threadDump", vim.empty_dict(), function(err, body)
        vim.schedule(function()
            local lines, why = nil, err and (err.message or tostring(err))
            if not why then
                lines, why = M._thread_dump_lines(body)
            end
            if not lines then
                if why == "canceled" then
                    -- The reference client reads "canceled" as a stopped
                    -- session. An open one has not started its program yet.
                    if not session.closed then
                        vim.notify(
                            "droid.nvim: the program may still be starting, run :DroidThreadDump again in a moment",
                            vim.log.levels.WARN
                        )
                    end
                    return
                end
                vim.notify("droid.nvim: Cannot get the thread dump: " .. tostring(why), vim.log.levels.ERROR)
                return
            end
            local buf = vim.api.nvim_create_buf(true, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
            vim.bo[buf].modifiable = false
            vim.bo[buf].bufhidden = "wipe"
            pcall(vim.api.nvim_buf_set_name, buf, "droid://thread-dump/" .. os.date "%H:%M:%S")
            vim.cmd("botright sbuffer " .. buf)
        end)
    end)
end

return M
