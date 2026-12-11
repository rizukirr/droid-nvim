# kotlin-lsp-clear-cache: Implementation Plan

**Spec:** docs/specs/2026-12-11-kotlin-lsp-clear-cache-design.md
**Goal:** Add `:DroidLspClearCache`, and make `:DroidCleanWorkspace` delete the kotlin-lsp indexes it misses.
**Architecture:** `kotlin/init.lua` remembers the `indexDir` each server reports in an `index-dir` file in the project's workspace directory, and gains a guarded delete plus a clear-and-restart that mirrors `M.restart`. `lsp/init.lua` registers the command and reads the remembered paths in `clean_workspace`.

## Global constraints
- No new runtime dependency.
- Follow existing patterns: `M.restart` in `kotlin/init.lua` for stop-then-start, `tests/lsp_spec.lua` for checks.
- Headless tests never touch the real `stdpath("cache")` or `~/.cache/JetBrains`: they use temp directories.
- Run limits: at most 3 verify rounds, at most $0 on paid runs
- Test commands: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` and `stylua --check lua tests`

### Task 1: Remember the index and :DroidLspClearCache → verify: both test commands exit 0 and the lsp_spec output has a line starting `ok  clear cache`

**Blocked by:** none

**Files:**
- Modify: `lua/droid/lsp/kotlin/init.lua` (the `on_init` function inside `vim.lsp.config("kotlin_ls", ...)`, and new functions after `M.restart`)
- Modify: `lua/droid/lsp/init.lua` (register the command after `DroidLspRestart`)
- Modify: `README.md` (table row after the `:DroidCleanWorkspace` row)
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [ ] Step 1: In `lua/droid/lsp/kotlin/init.lua`, replace

```lua
        on_init = function(c)
            if is_routed(c) then
                routed_ids[c.id] = true
            end
        end,
```

with

```lua
        on_init = function(c)
            if is_routed(c) then
                routed_ids[c.id] = true
            end
            M._remember_index_dir(c, ws)
        end,
```

- [ ] Step 2: In `lua/droid/lsp/kotlin/init.lua`, after the whole `function M.restart() ... end` block, add:

```lua

---------------------------------------------------------------------------
-- Index cache
---------------------------------------------------------------------------

--- The file in a workspace directory that keeps the index directory its
--- server last reported, so the index can be cleared when the server cannot
--- start (often because of that very index).
local INDEX_DIR_FILE = "index-dir"

--- Remember the index directory the server of `c` reported in `initialize`
--- (`capabilities.experimental.indexDir`). It lives outside droid's cache.
---@param c vim.lsp.Client
---@param ws string workspace directory of the project
function M._remember_index_dir(c, ws)
    local exp = c.server_capabilities and c.server_capabilities.experimental
    local dir = type(exp) == "table" and exp.indexDir or nil
    if type(dir) ~= "string" or dir == "" then
        return
    end
    vim.fn.mkdir(ws, "p")
    vim.fn.writefile({ dir }, ws .. "/" .. INDEX_DIR_FILE)
end

--- The index directory last remembered in a workspace directory.
---@param ws string
---@return string|nil
function M._known_index_dir(ws)
    local f = ws .. "/" .. INDEX_DIR_FILE
    if vim.fn.filereadable(f) == 0 then
        return nil
    end
    local dir = vim.fn.readfile(f)[1]
    return (dir and dir ~= "") and dir or nil
end

--- Whether `dir` may be deleted as an index: an existing directory at an
--- absolute path that is neither the root nor the home directory.
---@param dir string|nil
---@return boolean
function M._deletable(dir)
    if type(dir) ~= "string" or vim.fn.isabsolutepath(dir) == 0 then
        return false
    end
    local norm = vim.fs.normalize(dir)
    if norm == "/" or (vim.env.HOME and norm == vim.fs.normalize(vim.env.HOME)) then
        return false
    end
    return vim.fn.isdirectory(norm) == 1
end

--- Stop the server, shared one included, delete its index, and start again,
--- so the project is indexed from scratch.
function M.clear_cache()
    local ws = workspace_for(vim.fn.getcwd())
    local c = lsp_client.kotlin()
    if c then
        M._remember_index_dir(c, ws)
    end
    local dir = M._known_index_dir(ws)
    if not M._deletable(dir) then
        vim.notify(
            "droid.nvim: kotlin-lsp has not reported its index folder for this project yet. Start it once, then retry",
            vim.log.levels.WARN
        )
        return
    end
    if vim.fn.confirm("Delete the kotlin-lsp index and restart?\n" .. dir, "&Yes\n&No", 2) ~= 1 then
        return
    end
    M.stop(function()
        if vim.fn.delete(dir, "rf") ~= 0 then
            vim.notify("droid.nvim: could not delete " .. dir, vim.log.levels.ERROR)
        end
        initialised = false
        M.start(config.get())
        vim.notify("droid.nvim: kotlin-lsp index cleared, indexing again", vim.log.levels.INFO)
    end, { server = true })
end
```

- [ ] Step 3: In `lua/droid/lsp/init.lua`, replace

```lua
    vim.api.nvim_create_user_command("DroidLspRestart", M.restart, {})
```

with

```lua
    vim.api.nvim_create_user_command("DroidLspRestart", M.restart, {})
    vim.api.nvim_create_user_command("DroidLspClearCache", function()
        get_kotlin().clear_cache()
    end, {})
```

- [ ] Step 4: In `README.md`, after the table row starting `| \`:DroidCleanWorkspace\` |`, add:

```
| `:DroidLspClearCache` | Delete this project's kotlin-lsp index and restart the server, for a full reindex |
```

- [ ] Step 5: Append to `tests/lsp_spec.lua`:

```lua

check("clear cache remembers the index, guards the delete and clears on yes", function()
    local kl = require "droid.lsp.kotlin"
    local tmp = vim.fn.tempname()
    local ws = tmp .. "/ws"
    local index = tmp .. "/index/kotlin-server"
    vim.fn.mkdir(index, "p")

    kl._remember_index_dir({ server_capabilities = { experimental = {} } }, ws)
    assert(kl._known_index_dir(ws) == nil)
    kl._remember_index_dir({ server_capabilities = { experimental = { indexDir = index } } }, ws)
    assert(kl._known_index_dir(ws) == index, tostring(kl._known_index_dir(ws)))

    assert(kl._deletable(index))
    for _, bad in ipairs { "/", vim.env.HOME, "relative/dir", tmp .. "/missing" } do
        assert(not kl._deletable(bad), tostring(bad))
    end
    assert(not kl._deletable(nil))

    -- clear_cache keys the workspace on the cwd, inside droid's cache dir.
    local saved_cache, saved_start, saved_confirm = kl.workspace_cache_dir, kl.start, vim.fn.confirm
    local started = 0
    kl.workspace_cache_dir = function()
        return tmp .. "/cache"
    end
    kl.start = function()
        started = started + 1
    end
    local own_ws = tmp .. "/cache/" .. vim.fn.sha256(vim.fn.getcwd()):sub(1, 16)
    kl._remember_index_dir({ server_capabilities = { experimental = { indexDir = index } } }, own_ws)

    vim.fn.confirm = function()
        return 2
    end
    kl.clear_cache()
    assert(vim.fn.isdirectory(index) == 1 and started == 0)

    vim.fn.confirm = function()
        return 1
    end
    kl.clear_cache()
    assert(vim.fn.isdirectory(index) == 0 and started == 1)

    kl.workspace_cache_dir, kl.start, vim.fn.confirm = saved_cache, saved_start, saved_confirm
    vim.fn.delete(tmp, "rf")
end)
```

- [ ] Step 6: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [ ] Step 7: Run `stylua --check lua tests`. If it exits non-zero, run `stylua lua tests` and run both commands again.
- [ ] Step 8: Commit: `feat: :DroidLspClearCache deletes the kotlin-lsp index and restarts`

### Task 2: :DroidCleanWorkspace deletes the remembered indexes → verify: both test commands exit 0 and the lsp_spec output has a line starting `ok  clean workspace`

**Blocked by:** Task 1

**Files:**
- Modify: `lua/droid/lsp/init.lua` (`M.clean_workspace`)
- Modify: `README.md` (the `:DroidCleanWorkspace` table row)
- Modify: `tests/lsp_spec.lua` (append at end of file)

- [ ] Step 1: In `lua/droid/lsp/init.lua`, replace

```lua
    M.stop(function()
        local kotlin_dir = get_kotlin().workspace_cache_dir()
        if vim.fn.isdirectory(kotlin_dir) == 1 then
```

with

```lua
    M.stop(function()
        local kotlin = get_kotlin()
        local kotlin_dir = kotlin.workspace_cache_dir()
        -- The indexes live outside droid's cache, where each server reported
        -- them, so read their paths before the cache goes.
        for _, ws in ipairs(vim.fn.glob(kotlin_dir .. "/*", false, true)) do
            local index = kotlin._known_index_dir(ws)
            if kotlin._deletable(index) then
                vim.fn.delete(index, "rf")
            end
        end
        if vim.fn.isdirectory(kotlin_dir) == 1 then
```

- [ ] Step 2: In `README.md`, replace the table row starting `| \`:DroidCleanWorkspace\` |` with:

```
| `:DroidCleanWorkspace` | Stop all LSPs, shared Kotlin servers included, and clean cached workspaces and their kotlin-lsp indexes |
```

- [ ] Step 3: Append to `tests/lsp_spec.lua`:

```lua

check("clean workspace deletes the remembered indexes and the cache", function()
    local kl = require "droid.lsp.kotlin"
    local tmp = vim.fn.tempname()
    local cache = tmp .. "/cache"
    local index = tmp .. "/index/kotlin-server"
    vim.fn.mkdir(index, "p")
    kl._remember_index_dir({ server_capabilities = { experimental = { indexDir = index } } }, cache .. "/abc")

    local saved_cache = kl.workspace_cache_dir
    kl.workspace_cache_dir = function()
        return cache
    end
    require("droid.lsp").clean_workspace()
    kl.workspace_cache_dir = saved_cache

    assert(vim.fn.isdirectory(index) == 0, "index kept")
    assert(vim.fn.isdirectory(cache) == 0, "cache kept")
    vim.fn.delete(tmp, "rf")
end)
```

- [ ] Step 4: Run `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`
- [ ] Step 5: Run `stylua --check lua tests`. If it exits non-zero, run `stylua lua tests` and run both commands again.
- [ ] Step 6: Commit: `fix: :DroidCleanWorkspace also deletes the kotlin-lsp indexes`
