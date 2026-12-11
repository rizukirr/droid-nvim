# kotlin-lsp-extras: Implementation Plan

**Spec:** docs/specs/2026-12-11-kotlin-lsp-extras-design.md
**Goal:** Add thread dumps, the build-tool and import-state notices, and the inspection-options form to droid-nvim's kotlin-lsp client.
**Architecture:** `dap.lua` sends the thread dump request through an nvim-dap session it requires only when asked. `sync.lua` handles the two import notifications beside the existing `importLog` handling. A new `edit_options.lua` answers the form request with `vim.ui` prompts inside the coroutine Neovim runs server requests in.

## Global constraints
- No new runtime dependency. nvim-dap stays optional and is required only inside `:DroidThreadDump`.
- Follow existing patterns: handlers in `kotlin/init.lua` and `kotlin/extensions.lua`, import progress through `sync.lua`'s `report`, `tests/lsp_spec.lua` for checks.
- Run limits: at most 3 verify rounds, at most $0 on paid runs
- Test commands: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` and `stylua --check lua tests`

### Task 1: Thread dump → verify: both test commands exit 0 and the lsp_spec output has a line starting `ok  thread dump`

**Blocked by:** none

**Files:**
- Modify: `lua/droid/lsp/dap.lua` (add before the final `return M`)
- Modify: `lua/droid/lsp/commands.lua` (after the `DroidGoToSuper` block)
- Modify: `README.md` (debugging section)
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [x] Step 1: In `lua/droid/lsp/dap.lua`, before the final `return M`, add:

```lua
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
```

- [x] Step 2: In `lua/droid/lsp/commands.lua`, after the block

```lua
    cmd("DroidGoToSuper", function()
        require("droid.lsp.kotlin.super_declarations").go()
    end, {})
```

add:

```lua

    -- Dump the threads of the current nvim-dap session (Kotlin debug adapter)
    cmd("DroidThreadDump", function()
        require("droid.lsp.dap").thread_dump()
    end, {})
```

- [x] Step 3: In `README.md`, after the paragraph that ends with `Program output shows in the nvim-dap REPL and console. Requires \`kotlin_ls\` to be attached.`, add a blank line and:

```
`:DroidThreadDump` opens the threads of the current debug session, with their stacks, in a scratch buffer. It works while the program runs or is paused.
```

- [x] Step 4: Append to `tests/lsp_spec.lua`:

```lua

check("thread dump opens the answer in a buffer and warns without the capability", function()
    local droid_dap_dump = require "droid.lsp.dap"
    assert(select(2, droid_dap_dump._thread_dump_lines {}) ~= nil)
    local lines = assert(droid_dap_dump._thread_dump_lines { text = "main\n  at A.kt:1" })
    assert(#lines == 2 and lines[2] == "  at A.kt:1", vim.inspect(lines))

    local warned
    local saved_notify = vim.notify
    vim.notify = function(msg)
        warned = msg
    end
    local session = {
        capabilities = { supportsThreadDumpRequest = true },
        request = function(_, command, _, cb)
            assert(command == "intellij/threadDump")
            cb(nil, { text = "Thread main\n  at Main.kt:3" })
        end,
    }
    package.loaded.dap = {
        session = function()
            return session
        end,
    }
    droid_dap_dump.thread_dump()
    vim.wait(100)
    local found
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_get_name(b):find("droid://thread-dump/", 1, true) then
            found = vim.api.nvim_buf_get_lines(b, 0, -1, false)
        end
    end
    assert(found and found[1] == "Thread main", vim.inspect(found))

    session.capabilities = {}
    warned = nil
    droid_dap_dump.thread_dump()
    assert(warned and warned:find("cannot dump", 1, true), tostring(warned))

    package.loaded.dap = nil
    vim.notify = saved_notify
end)
```

- [x] Step 5: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [x] Step 6: Run `stylua --check lua tests`. If it exits non-zero, run `stylua lua tests` and run both commands again.
- [x] Step 7: Commit: `feat: :DroidThreadDump shows the threads of a debug session`

### Task 2: Import status and state → verify: both test commands exit 0 and the lsp_spec output has lines starting `ok  import status` and `ok  import state`

**Blocked by:** Task 1

**Files:**
- Modify: `lua/droid/lsp/kotlin/sync.lua` (new section before the `-- Workspace reload` section)
- Modify: `lua/droid/lsp/kotlin/init.lua` (the `handlers` table inside `vim.lsp.config("kotlin_ls", ...)`)
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [x] Step 1: In `lua/droid/lsp/kotlin/sync.lua`, find the section header

```lua
---------------------------------------------------------------------------
-- Workspace reload
---------------------------------------------------------------------------
```

and insert directly before it:

```lua
---------------------------------------------------------------------------
-- workspaceImportStatus and workspaceImportState
---------------------------------------------------------------------------

--- Folders warned about since their build-tool prompt was dismissed.
local warned_blocked = {}

--- Handle `intellij/workspaceImportStatus`. A folder with both Gradle and
--- Maven waits for the user to pick one in the server's prompt. Once that
--- prompt is dismissed nothing imports, so say how to get it back: a reload
--- makes the server ask again.
---@param params table { blockedFolders: { folderUri: string, reason: string, candidates: string[], dismissed: boolean }[] }
function M.on_import_status(params)
    for _, f in ipairs((params or {}).blockedFolders or {}) do
        if f.reason == "ambiguousBuildSystem" and f.dismissed then
            if not warned_blocked[f.folderUri] then
                warned_blocked[f.folderUri] = true
                vim.notify(
                    ("droid.nvim: kotlin-lsp paused the import of %s, which has both %s. Run :DroidLspRefresh to choose a build tool"):format(
                        vim.uri_to_fname(f.folderUri),
                        table.concat(f.candidates or {}, " and ")
                    ),
                    vim.log.levels.WARN
                )
            end
        elseif f.folderUri then
            warned_blocked[f.folderUri] = nil
        end
    end
end

--- Handle `intellij/workspaceImportState`, sent when an import cycle ends.
--- It closes a progress that `importLog` left open, such as for a cancelled
--- import or one paused for a build-tool choice.
---@param params table { phase: string, message?: string, folders?: { status: string }[] }
function M.on_import_state(params)
    params = params or {}
    if type(params.message) == "string" and params.message ~= "" then
        append("[import] " .. params.message)
    end
    if not progress_open then
        return
    end
    local blocked = false
    for _, f in ipairs(params.folders or {}) do
        blocked = blocked or f.status == "BLOCKED"
    end
    local text = params.phase == "CANCELLED" and "Project import cancelled"
        or params.phase == "FAILED" and "Project import failed, see :DroidLspLog"
        or blocked and "Project import paused until a build tool is chosen"
        or "Project import complete"
    report("end", text)
    progress_open = false
end

```

- [x] Step 2: In `lua/droid/lsp/kotlin/init.lua`, in the `handlers` table, after

```lua
            ["intellij/importLog"] = function(_, params, _)
                sync.on_import_log(kotlin_cfg, params)
            end,
```

add:

```lua
            ["intellij/workspaceImportStatus"] = function(_, params, _)
                sync.on_import_status(params)
            end,
            ["intellij/workspaceImportState"] = function(_, params, _)
                sync.on_import_state(params)
            end,
```

- [x] Step 3: Append to `tests/lsp_spec.lua`:

```lua

local sync_extras = require "droid.lsp.kotlin.sync"

check("import status warns once per dismissed build-tool prompt", function()
    local warnings = 0
    local saved_notify = vim.notify
    vim.notify = function()
        warnings = warnings + 1
    end
    local function status(dismissed)
        sync_extras.on_import_status {
            blockedFolders = {
                {
                    folderUri = "file:///p/both/",
                    reason = "ambiguousBuildSystem",
                    candidates = { "gradle", "maven" },
                    dismissed = dismissed,
                },
            },
        }
    end
    status(false)
    status(true)
    status(true)
    assert(warnings == 1, tostring(warnings))
    status(false)
    status(true)
    assert(warnings == 2, tostring(warnings))
    vim.notify = saved_notify
end)

check("import state ends an open import progress by phase", function()
    local client = require "droid.lsp.client"
    local saved_kotlin, saved_progress = client.kotlin, vim.lsp.handlers["$/progress"]
    local last
    client.kotlin = function()
        return { id = 1 }
    end
    vim.lsp.handlers["$/progress"] = function(_, params)
        last = params.value
    end
    local cases = {
        { { phase = "CANCELLED" }, "Project import cancelled" },
        { { phase = "FAILED", message = "boom" }, "Project import failed, see :DroidLspLog" },
        { { phase = "FINISHED", folders = { { status = "BLOCKED" } } }, "Project import paused until a build tool is chosen" },
        { { phase = "FINISHED" }, "Project import complete" },
    }
    for _, case in ipairs(cases) do
        sync_extras.on_import_log({}, { message = "Importing" })
        sync_extras.on_import_state(case[1])
        assert(last.kind == "end" and last.message == case[2], vim.inspect(last))
    end
    last = nil
    sync_extras.on_import_state { phase = "FINISHED" }
    assert(last == nil, vim.inspect(last))
    client.kotlin, vim.lsp.handlers["$/progress"] = saved_kotlin, saved_progress
end)
```

- [x] Step 4: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [x] Step 5: Run `stylua --check lua tests`. If it exits non-zero, run `stylua lua tests` and run both commands again.
- [x] Step 6: Commit: `feat: say when kotlin-lsp waits for a build tool, and end import progress on every outcome`

### Task 3: Inspection options form → verify: both test commands exit 0 and the lsp_spec output has a line starting `ok  edit options`

**Blocked by:** Task 2

**Files:**
- Create: `lua/droid/lsp/kotlin/edit_options.lua`
- Modify: `lua/droid/lsp/kotlin/extensions.lua` (`M.capabilities` and `M.handlers`)
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [x] Step 1: Create `lua/droid/lsp/kotlin/edit_options.lua`:

```lua
--- kotlin-lsp's `intellij/editOptions` request: a form for the options of a
--- fix or an inspection, which the reference client editOptions.ts shows in a
--- webview. Here it is a menu of fields, each edited with vim.ui prompts.
--- Neovim runs a server request in a coroutine, so the prompts can wait for
--- the user before the answer goes back.

local M = {}

local unpack = unpack or table.unpack

--- Text without HTML tags, trimmed.
---@param s any
---@return string
local function plain(s)
    if type(s) ~= "string" then
        return ""
    end
    return vim.trim((s:gsub("<[^>]*>", "")))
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
```

- [x] Step 2: In `lua/droid/lsp/kotlin/extensions.lua`, replace

```lua
    copyToClipboard = true,
    runEditorCommand = true,
}
```

with

```lua
    copyToClipboard = true,
    runEditorCommand = true,
    editOptions = true,
}
```

- [x] Step 3: In `lua/droid/lsp/kotlin/extensions.lua`, replace

```lua
    ["intellij/showConflicts"] = M.show_conflicts,
}
```

with

```lua
    ["intellij/showConflicts"] = M.show_conflicts,
    ["intellij/editOptions"] = function(err, params, ctx)
        return require("droid.lsp.kotlin.edit_options").handler(err, params, ctx)
    end,
}
```

- [x] Step 4: Append to `tests/lsp_spec.lua`:

```lua

local edit_options = require "droid.lsp.kotlin.edit_options"

check("edit options flattens the form, applies edits and cancels with an empty object", function()
    local components = {
        {
            kind = "group",
            label = "Group",
            children = {
                { kind = "checkbox", bindId = "strict", label = "<b>Strict</b> mode" },
                { kind = "number", bindId = "max", prefix = "Max length", suffix = "", min = 1, max = 200 },
            },
        },
        { kind = "radioButton", bindId = "style", key = "a", label = "Style A" },
        { kind = "radioButton", bindId = "style", key = "b", label = "Style B" },
        { kind = "separator" },
        { kind = "checkboxPanel", checkboxes = { { bindId = "inner", label = "Inner" } } },
        {
            kind = "table",
            label = "Pairs",
            columns = { { bindId = "left", name = "Left" }, { bindId = "right", name = "Right" } },
        },
    }
    local fields = edit_options._fields(components)
    local kinds = vim.tbl_map(function(f)
        return f.kind
    end, fields)
    assert(vim.deep_equal(kinds, { "checkbox", "number", "radio", "checkbox", "table" }), vim.inspect(kinds))
    assert(fields[1].label == "Strict mode" and fields[3].label == "Style A / Style B", vim.inspect(fields))

    -- Scripted answers: each select picks by a predicate, each input returns a string.
    local script = {}
    local saved_select, saved_input = vim.ui.select, vim.ui.input
    vim.ui.select = function(items, opts, cb)
        local step = table.remove(script, 1)
        for _, it in ipairs(items) do
            if step(it, opts.format_item(it)) then
                return cb(it)
            end
        end
        cb(nil)
    end
    vim.ui.input = function(_, cb)
        cb(table.remove(script, 1))
    end
    local function pick(text)
        return function(_, shown)
            return shown:find(text, 1, true) == 1
        end
    end

    local params = {
        title = "Options",
        components = components,
        values = { strict = false, max = 80, style = "a", inner = true, left = { "x" }, right = { vim.NIL } },
        okLabel = "OK",
        cancelLabel = "Cancel",
    }
    script = {
        pick "Strict mode",
        pick "Max length",
        "120",
        pick "Pairs",
        pick "Add row",
        "k | v",
        pick "Done",
        pick "OK",
    }
    local result = coroutine.wrap(function()
        return edit_options.handler(nil, params)
    end)()
    local v = result.values
    assert(v.strict == true and v.max == 120 and v.style == "a", vim.inspect(v))
    assert(vim.deep_equal(v.left, { "x", "k" }) and vim.deep_equal(v.right, { "", "v" }), vim.inspect(v))

    script = { pick "Cancel" }
    local cancelled = coroutine.wrap(function()
        return edit_options.handler(nil, params)
    end)()
    assert(next(cancelled) == nil and vim.json.encode(cancelled) == "{}", vim.inspect(cancelled))

    vim.ui.select, vim.ui.input = saved_select, saved_input
end)
```

- [x] Step 5: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [x] Step 6: Run `stylua --check lua tests`. If it exits non-zero, run `stylua lua tests` and run both commands again.
- [x] Step 7: Commit: `feat: answer kotlin-lsp's inspection options form with vim.ui prompts`
