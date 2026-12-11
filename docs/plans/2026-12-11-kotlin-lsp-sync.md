# kotlin-lsp-sync: Implementation Plan

**Spec:** docs/specs/2026-12-11-kotlin-lsp-sync-design.md
**Goal:** Add Go to Super, Run/Debug main lenses and completion case sensitivity to droid-nvim's kotlin-lsp client, and correct the Compose comment.
**Architecture:** A new `super_declarations.lua` mirrors `related_tests.lua`. `dap.lua` gains a pure lens-to-launch-config builder and a runner that requires nvim-dap only when called. `kotlin/init.lua` sends the new init options, wires the lens command through the client's `commands` field, and enables code lens on attach.

## Global constraints
- No new runtime dependency. nvim-dap stays optional and is required only when a lens runs.
- Follow existing patterns: `related_tests.lua` for the request and picker, the inlay-hint LspAttach autocmd for code lens, `tests/lsp_spec.lua` for checks.
- Neovim 0.12+ APIs only.
- Run limits: at most 3 verify rounds, at most $0 on paid runs
- Test command: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`

### Task 1: Go to Super → verify: the test command exits 0 and its output contains a line starting `ok  Go to Super`

**Blocked by:** none

**Files:**
- Create: `lua/droid/lsp/kotlin/super_declarations.lua`
- Modify: `lua/droid/lsp/commands.lua:230-232` (add a command after `DroidGoToTest`)
- Modify: `README.md:496` (add a row after the `:DroidGoToTest` row)
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [x] Step 1: Create `lua/droid/lsp/kotlin/super_declarations.lua`:

```lua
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
```

- [x] Step 2: In `lua/droid/lsp/commands.lua`, after the `DroidGoToTest` block (the `end, {})` that closes it), add:

```lua

    -- Jump to the declaration the one at the cursor overrides or implements (Kotlin LSP specific)
    cmd("DroidGoToSuper", function()
        require("droid.lsp.kotlin.super_declarations").go()
    end, {})
```

- [x] Step 3: In `README.md`, after the `| \`:DroidGoToTest\` | ...` table row, add:

```
| `:DroidGoToSuper` | Jump to the declaration the one at the cursor overrides or implements (Kotlin only) |
```

- [x] Step 4: Append to `tests/lsp_spec.lua`:

```lua

local super = require "droid.lsp.kotlin.super_declarations"

check("Go to Super notifies for none, jumps for one and picks for several", function()
    local loc = function(uri, line)
        return { uri = uri, range = { start = { line = line, character = 0 }, ["end"] = { line = line, character = 3 } } }
    end
    local notified, shown, picked
    local saved_notify, saved_show, saved_select = vim.notify, vim.lsp.util.show_document, vim.ui.select
    vim.notify = function(msg)
        notified = msg
    end
    vim.lsp.util.show_document = function(l)
        shown = l
    end
    vim.ui.select = function(items)
        picked = items
    end

    super._show({ { targets = {} } }, "utf-16")
    assert(notified == super.NO_RESULTS, tostring(notified))
    super._show(vim.NIL, "utf-16")

    local a = loc("file:///p/Base.kt", 4)
    super._show({ { targets = { { location = a, implements = false } } } }, "utf-16")
    assert(shown == a, vim.inspect(shown))

    local b = loc("file:///p/Iface.kt", 2)
    super._show({ { targets = { { location = a, implements = false }, { location = b, implements = true } } } }, "utf-16")
    assert(picked and #picked == 2 and picked[2] == b, vim.inspect(picked))

    vim.notify, vim.lsp.util.show_document, vim.ui.select = saved_notify, saved_show, saved_select
end)
```

- [x] Step 5: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [x] Step 6: Commit: `feat: :DroidGoToSuper jumps to the declaration a member overrides`

### Task 2: Init options and the Compose comment → verify: the test command exits 0 and its output contains a line starting `ok  init options carry runMainCodeLens`

**Blocked by:** Task 1

**Files:**
- Modify: `lua/droid/lsp/kotlin/init.lua:354-358` (`M._init_options`)
- Modify: `lua/droid/config.lua:31-34` (comment and new option)
- Modify: `README.md:110-135` (options block) and `README.md:562` (Compose limitation line)
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [x] Step 1: In `lua/droid/lsp/kotlin/init.lua`, in `M._init_options`, replace

```lua
    opts.defaultSdk = kotlin_cfg.jdk_for_symbol_resolution
```

with

```lua
    opts.defaultSdk = kotlin_cfg.jdk_for_symbol_resolution
    -- droid handles the `intellij.jvm.runMain` command of the Run/Debug lenses.
    opts.runMainCodeLens = true
    if kotlin_cfg.completion_case_sensitivity then
        opts.completion = { caseSensitivity = kotlin_cfg.completion_case_sensitivity }
    end
```

- [x] Step 2: In `lua/droid/config.lua`, replace

```lua
            -- Codes to hide only on declarations carrying one of the annotations.
            -- kotlin-lsp has no Compose support, so it reports every @Composable
            -- function as badly named; Android Studio and ktlint both exempt them.
            suppress_when_annotated = { FunctionName = { "Composable" } },
```

with

```lua
            -- Codes to hide only on declarations carrying one of the annotations.
            -- kotlin-lsp before 271.3588.0 reports every @Composable function as
            -- badly named. 271.3588.0 fixed it, and the rule stays for older servers.
            suppress_when_annotated = { FunctionName = { "Composable" } },
            -- Case matching of completion: "none", "firstLetter" or "all". nil keeps
            -- the server default, "firstLetter". Applies after :DroidLspRestart.
            completion_case_sensitivity = nil,
```

- [x] Step 3: In `README.md`, in the options block, after the line `            suppress_when_annotated = { FunctionName = { "Composable" } },` add:

```
            completion_case_sensitivity = nil, -- "none", "firstLetter" or "all"; nil keeps the server default
```

- [x] Step 4: In `README.md`, replace the line starting `- Jetpack Compose or KMP is not supported yet.` with:

```
- Jetpack Compose or KMP is not supported yet. kotlin-lsp before 271.3588.0 reports every `@Composable` function as badly named, so droid hides `FunctionName` on annotated declarations by default (`suppress_when_annotated`)
```

  Keep any text that follows `(`suppress_when_annotated`)` on that line unchanged.

- [x] Step 5: Append to `tests/lsp_spec.lua`:

```lua

check("init options carry runMainCodeLens and the completion case sensitivity", function()
    local opts = kotlin_lsp._init_options {}
    assert(opts.runMainCodeLens == true, vim.inspect(opts))
    assert(opts.completion == nil, vim.inspect(opts))
    local set = kotlin_lsp._init_options { completion_case_sensitivity = "none" }
    assert(set.completion and set.completion.caseSensitivity == "none", vim.inspect(set))
end)
```

- [x] Step 6: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [x] Step 7: Commit: `feat: run-main lens option and completion case sensitivity for kotlin-lsp`

### Task 3: Run and Debug lenses → verify: the test command exits 0 and its output contains a line starting `ok  run-main lens`

**Blocked by:** Task 2

**Files:**
- Modify: `lua/droid/lsp/dap.lua:1-3` (header comment) and end of file (before `return M`)
- Modify: `lua/droid/lsp/kotlin/init.lua:428-434` (`commands` field) and the inlay-hint LspAttach block (code lens autocmd after it)
- Modify: `lua/droid/config.lua` (new `code_lens` option, after `completion_case_sensitivity`)
- Modify: `README.md` options block
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [x] Step 1: In `lua/droid/lsp/dap.lua`, replace

```lua
--- Dependency-free DAP helper for droid.nvim.
--- Ships adapters and configurations only. This module NEVER `require`s
--- nvim-dap. Users wire it into their own nvim-dap config:
```

with

```lua
--- DAP helper for droid.nvim.
--- Ships adapters and configurations. It requires nvim-dap only in
--- `run_main`, when a Run or Debug lens runs. Users wire it into their own
--- nvim-dap config:
```

- [x] Step 2: In `lua/droid/lsp/dap.lua`, before the final `return M`, add:

```lua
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
```

- [x] Step 3: In `lua/droid/lsp/kotlin/init.lua`, inside `vim.lsp.config("kotlin_ls", { ... })`, after the line `        init_options = init_opts,` add:

```lua
        -- The command of the Run and Debug lenses above `main`.
        commands = {
            ["intellij.jvm.runMain"] = function(command)
                require("droid.lsp.dap").run_main(command)
            end,
        },
```

- [x] Step 4: In `lua/droid/lsp/kotlin/init.lua`, after the `if ih and ih.enabled ~= false then ... end` block that creates the `DroidKotlinInlayHints` autocmd, add:

```lua

    -- Show code lenses (Run and Debug above `main`) when kotlin_ls attaches
    if kotlin_cfg.code_lens ~= false then
        vim.api.nvim_create_autocmd("LspAttach", {
            group = vim.api.nvim_create_augroup("DroidKotlinCodeLens", { clear = true }),
            callback = function(ev)
                local c = vim.lsp.get_client_by_id(ev.data.client_id)
                if c and c.name == "kotlin_ls" and c:supports_method "textDocument/codeLens" then
                    vim.lsp.codelens.enable(true, { bufnr = ev.buf })
                end
            end,
        })
    end
```

- [x] Step 5: In `lua/droid/config.lua`, after the line `            completion_case_sensitivity = nil,` add:

```lua
            code_lens = true, -- Show Run/Debug lenses above main functions; running one needs nvim-dap
```

- [x] Step 6: In `README.md`, in the options block, after the `completion_case_sensitivity` line add:

```
            code_lens = true,              -- Run/Debug lenses above main (running one needs nvim-dap)
```

- [x] Step 7: Append to `tests/lsp_spec.lua`:

```lua

check("run-main lens arguments become a launch configuration", function()
    local droid_dap_lens = require "droid.lsp.dap"
    local g = droid_dap_lens._run_main_config {
        mainClass = "com.example.AppKt",
        uri = "file:///p/app/src/main/kotlin/App.kt",
        noDebug = true,
        tool = "gradle",
    }
    assert(g.type == "intellij_gradle" and g.request == "launch", vim.inspect(g))
    assert(g.name == "AppKt" and g.mainClass == "com.example.AppKt", vim.inspect(g))
    assert(g.file == "/p/app/src/main/kotlin/App.kt" and g.tool == "gradle" and g.noDebug == true, vim.inspect(g))

    local j = droid_dap_lens._run_main_config { mainClass = "Main", noDebug = false, tool = vim.NIL }
    assert(j.type == "intellij_jvm" and j.name == "Main" and j.noDebug == false, vim.inspect(j))
    assert(j.file == nil and j.tool == nil, vim.inspect(j))
end)
```

- [x] Step 8: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [x] Step 9: Commit: `feat: Run and Debug lenses above main through nvim-dap`
