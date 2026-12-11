# kotlin-lsp-polish: Implementation Plan

**Spec:** docs/specs/2026-12-11-kotlin-lsp-polish-design.md
**Goal:** Fix four rough edges: stack frames in import progress, debugged programs left running when droid stops kotlin-lsp, the bare "canceled" thread dump error, and a stale README Android section.
**Architecture:** Each fix sits in the module that owns the behaviour: `sync.on_import_log` picks the progress label, a new `dap.end_sessions` is called first in `kotlin.stop`, `dap.thread_dump`'s error path branches on "canceled", and the README section is rewritten.

## Global constraints
- Tests run headless: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` and `tests/android_spec.lua`, and `stylua --check lua tests` passes.
- No new dependency.
- No em dash, no semicolon, straight quotes in comments, docs and commit messages. No Co-Authored-By or generated-by lines in commits.

### Task 1: Stack frames never become the import progress label → verify: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` exits 0 and its output has at least 1 line matching `^ok  import progress skips stack frames`, and `stylua --check lua tests` exits 0

**Blocked by:** none

**Files:**
- Modify: `lua/droid/lsp/kotlin/sync.lua`
- Modify: `tests/lsp_spec.lua`

- [x] Step 1: In `lua/droid/lsp/kotlin/sync.lua`, directly above the line `--- Handle one \`intellij/importLog\` notification.`, add:

```lua
--- Whether a line of Gradle output is a frame of a stack trace, with or
--- without the "[tool] " prefix the log line carries.
---@param s string
---@return boolean
local function is_frame(s)
    s = s:gsub("^%[[^%]]*%]", "")
    return s:match "^%s*at%s" ~= nil or s:match "^%s*%.%.%.%s*%d+%s+more" ~= nil
end

```

- [x] Step 2: In `M.on_import_log` of the same file, replace this block:

```lua
    -- A message can carry many lines of Gradle output. Progress shows one
    -- label, so use the last line with something in it.
    local label = line
    for i = #lines, 1, -1 do
        if vim.trim(lines[i]) ~= "" then
            label = lines[i]
            break
        end
    end

    if params.failed then
        report("end", (params.tool or "Project") .. " import failed, see :DroidLspLog")
        progress_open = false
    elseif params.succeeded then
        report("end", "Project import complete")
        progress_open = false
    elseif progress_open then
```

with:

```lua
    -- A message can carry many lines of Gradle output. Progress shows one
    -- label, so use the last line with something in it that is not a stack
    -- frame. A message of stack frames only moves no progress.
    local label
    for i = #lines, 1, -1 do
        if vim.trim(lines[i]) ~= "" and not is_frame(lines[i]) then
            label = lines[i]
            break
        end
    end

    if params.failed then
        report("end", (params.tool or "Project") .. " import failed, see :DroidLspLog")
        progress_open = false
    elseif params.succeeded then
        report("end", "Project import complete")
        progress_open = false
    elseif not label then
        return
    elseif progress_open then
```

- [x] Step 3: In `tests/lsp_spec.lua`, directly after the `end)` that closes the check named `import state ends an open import progress by phase`, add:

```lua

check("import progress skips stack frames", function()
    local client = require "droid.lsp.client"
    local saved_kotlin, saved_progress = client.kotlin, vim.lsp.handlers["$/progress"]
    local calls = {}
    client.kotlin = function()
        return { id = 1 }
    end
    vim.lsp.handlers["$/progress"] = function(_, params)
        calls[#calls + 1] = params.value
    end
    sync_extras.on_import_state { phase = "CANCELLED" }
    calls = {}
    sync_extras.on_import_log({}, { tool = "Gradle", message = "\tat org.gradle.A.run(A.java:1)\n\t... 12 more" })
    assert(#calls == 0, vim.inspect(calls))
    sync_extras.on_import_log({}, { tool = "Gradle", message = "BUILD FAILED\n\tat org.gradle.A.run(A.java:1)" })
    assert(#calls == 1 and calls[1].kind == "begin" and calls[1].message == "[Gradle] BUILD FAILED", vim.inspect(calls))
    sync_extras.on_import_log({}, { tool = "Gradle", message = "    at org.gradle.B.run(B.java:2)" })
    assert(#calls == 1, vim.inspect(calls))
    sync_extras.on_import_log({}, { tool = "Gradle", failed = true, message = "\tat org.gradle.C.run(C.java:3)" })
    assert(#calls == 2 and calls[2].kind == "end", vim.inspect(calls))
    client.kotlin, vim.lsp.handlers["$/progress"] = saved_kotlin, saved_progress
end)
```

- [x] Step 4: Run `stylua lua tests`, then `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` and `stylua --check lua tests`.
- [x] Step 5: Commit `lua/droid/lsp/kotlin/sync.lua` and `tests/lsp_spec.lua` with the message `fix: keep stack frames out of the kotlin import progress`.

### Task 2: droid ends its debug sessions before it stops kotlin-lsp → verify: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` exits 0 and its output has at least 1 line matching `^ok  stopping kotlin-lsp ends droid's debug sessions first`, and `stylua --check lua tests` exits 0

**Blocked by:** Task 1

**Files:**
- Modify: `lua/droid/lsp/dap.lua`
- Modify: `lua/droid/lsp/kotlin/init.lua`
- Modify: `tests/lsp_spec.lua`

- [x] Step 1: In `lua/droid/lsp/dap.lua`, directly above the line `--- Dump the threads of the current nvim-dap session into a scratch buffer,`, add:

```lua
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

```

- [x] Step 2: In `lua/droid/lsp/kotlin/init.lua`, in `function M.stop(on_done, opts)`, make this the first line of the body, before `local caller_done = on_done or function() end`:

```lua
    require("droid.lsp.dap").end_sessions(3000)
```

- [x] Step 3: In `tests/lsp_spec.lua`, directly after the `end)` that closes the check named `import progress skips stack frames`, add:

```lua

check("stopping kotlin-lsp ends droid's debug sessions first", function()
    local droid_dap_end = require "droid.lsp.dap"
    local sent = {}
    local function session(type, closed)
        return {
            config = { type = type },
            closed = closed,
            request = function(_, command, args, cb)
                sent[#sent + 1] = type .. ":" .. command .. ":" .. tostring(args.terminateDebuggee)
                vim.schedule(function()
                    cb(nil, {})
                end)
            end,
        }
    end
    package.loaded.dap = {
        sessions = function()
            return { session "intellij_gradle", session "python", session("intellij_jvm", true) }
        end,
    }
    local t0 = vim.uv.hrtime()
    droid_dap_end.end_sessions(3000)
    assert(#sent == 1 and sent[1] == "intellij_gradle:disconnect:true", vim.inspect(sent))
    assert((vim.uv.hrtime() - t0) / 1e6 < 1000, "kept waiting after the answer")
    package.loaded.dap = nil
    droid_dap_end.end_sessions(3000)

    local saved_end, called = droid_dap_end.end_sessions, false
    droid_dap_end.end_sessions = function()
        called = true
    end
    local done = false
    require("droid.lsp.kotlin").stop(function()
        done = true
    end)
    vim.wait(2000, function()
        return done
    end)
    droid_dap_end.end_sessions = saved_end
    assert(called and done, vim.inspect { called = called, done = done })
end)
```

- [x] Step 4: Run `stylua lua tests`, then `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` and `stylua --check lua tests`.
- [x] Step 5: Commit `lua/droid/lsp/dap.lua`, `lua/droid/lsp/kotlin/init.lua` and `tests/lsp_spec.lua` with the message `fix: end droid's debug sessions before stopping kotlin-lsp`.

### Task 3: A canceled thread dump on an open session says the program may still be starting → verify: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` exits 0 and its output has at least 1 line matching `^ok  thread dump explains a canceled answer`, and `stylua --check lua tests` exits 0

**Blocked by:** Task 2

**Files:**
- Modify: `lua/droid/lsp/dap.lua`
- Modify: `tests/lsp_spec.lua`

- [x] Step 1: In `lua/droid/lsp/dap.lua`, in `M.thread_dump`, replace:

```lua
            if not lines then
                vim.notify("droid.nvim: Cannot get the thread dump: " .. tostring(why), vim.log.levels.ERROR)
                return
            end
```

with:

```lua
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
```

- [x] Step 2: In `tests/lsp_spec.lua`, directly after the `end)` that closes the check named `stopping kotlin-lsp ends droid's debug sessions first`, add:

```lua

check("thread dump explains a canceled answer", function()
    local droid_dap_cancel = require "droid.lsp.dap"
    local warned
    local saved_notify = vim.notify
    vim.notify = function(msg)
        warned = msg
    end
    local answer
    local session = {
        capabilities = { supportsThreadDumpRequest = true },
        request = function(_, _, _, cb)
            cb({ message = answer }, nil)
        end,
    }
    package.loaded.dap = {
        session = function()
            return session
        end,
    }
    local function dump(message, closed)
        answer, session.closed, warned = message, closed, nil
        droid_dap_cancel.thread_dump()
        vim.wait(100)
        return warned
    end
    local open = dump("canceled", false)
    assert(open and open:find("still be starting", 1, true), tostring(open))
    local closed = dump("canceled", true)
    assert(closed == nil, tostring(closed))
    local other = dump("the VM is gone", false)
    assert(other and other:find("Cannot get the thread dump: the VM is gone", 1, true), tostring(other))
    package.loaded.dap = nil
    vim.notify = saved_notify
end)
```

- [x] Step 3: Run `stylua lua tests`, then `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` and `stylua --check lua tests`.
- [x] Step 4: Commit `lua/droid/lsp/dap.lua` and `tests/lsp_spec.lua` with the message `fix: say a thread dump may come too early instead of canceled`.

### Task 4: README Android section matches kotlin-lsp 271.3588.0 → verify: `sed -n '/What may not work/,/Workarounds/p' README.md | grep -ciE 'definition|references|workspace symbol'` prints 0, and `grep -c 'Android Gradle Plugin (experimental)' README.md` prints at least 1

**Blocked by:** none

**Files:**
- Modify: `README.md`

- [x] Step 1: In `README.md`, replace everything from the line `### Kotlin LSP Cross-File Navigation` through the line that starts with `**Note:** This limitation is specific to Kotlin LSP` (both included) with:

```markdown
### Kotlin LSP and Android projects

JetBrains' Kotlin LSP is experimental, and it marks its Android Gradle Plugin support as experimental. With kotlin-lsp 271.3588.0, a small Android app imports and navigates across files.

**What works:**
- Hover and type information
- Code completion
- Diagnostics and error checking
- Inlay hints
- Go-to-definition across files
- Find-references across the workspace
- Workspace symbol search (`:DroidWorkspaceSymbols`)
- Document symbols (`:DroidSymbols`)
- Organize imports (`:DroidImports`)

**What may not work:**
- Jetpack Compose or KMP is not supported yet. kotlin-lsp before 271.3588.0 reports every `@Composable` function as badly named, so droid hides `FunctionName` on annotated declarations by default (`suppress_when_annotated`)

**Workarounds:**
- Use `:DroidBuild` to catch compilation errors
- With Android Studio running and the project open, use `:DroidDeclaration` and `:DroidUsages`. They ask Studio's index, which reaches across files and modules

**Note:** The JetBrains Kotlin LSP README lists "Android Gradle Plugin (experimental)" among its supported build systems.
```

- [x] Step 2: Run `sed -n '/What may not work/,/Workarounds/p' README.md | grep -ciE 'definition|references|workspace symbol'` and `grep -c 'Android Gradle Plugin (experimental)' README.md`.
- [x] Step 3: Commit `README.md` with the message `docs: Android projects navigate across files with kotlin-lsp 271.3588.0`.
