---
title: kotlin-lsp-clear-cache
date: 2026-12-11
status: approved
---

# kotlin-lsp-clear-cache: Design

## Problem

kotlin-lsp keeps its index outside droid's cache, in the directory it reports as `capabilities.experimental.indexDir` in its `initialize` result (observed in the installed 271.3588.0: `~/.cache/JetBrains/IntelliJServer/workspaces/<hash>/index/kotlin-server`). A broken index needs that directory deleted while the server is stopped, and droid has no command for it. `:DroidCleanWorkspace` says it cleans cached workspaces but deletes only `stdpath("cache")/droid-kotlin-workspaces`, which holds logs and locks, and leaves the indexes (hundreds of MB each here) on disk.

## Goals

1. On every kotlin_ls start, droid writes the `indexDir` the server reports into the file `index-dir` inside that project's workspace directory (`workspace_for(cwd)`). Criterion: a headless test calls `M._remember_index_dir` with a fake client and a temp workspace and reads it back with `M._known_index_dir`. A client that reports no `indexDir` writes nothing.
2. `M._deletable(dir)` is true only for an absolute path to an existing directory that is not `/` and not `$HOME`. Criterion: a headless test covers a temp directory (true), `/`, `$HOME`, a relative path, a missing path and nil (false).
3. `:DroidLspClearCache` refreshes the remembered path from the running client, asks for confirmation showing the path, stops the server (shared one included, waiting for its exit), deletes the directory, and starts kotlin_ls again. With no deletable remembered path it warns and does nothing. Criterion: the command exists in `lua/droid/lsp/init.lua`, and a headless test with a stubbed `vim.fn.confirm` answering yes and no clients running sees the temp index directory deleted, and with confirm answering no sees it kept.
4. `:DroidCleanWorkspace` also deletes every deletable index directory remembered under the droid workspace cache before it deletes that cache. Criterion: a headless test with `workspace_cache_dir` pointed at a temp directory holding one remembered index sees both the index and the cache deleted.
5. README lists `:DroidLspClearCache` and says `:DroidCleanWorkspace` also removes the kotlin-lsp indexes. Criterion: grep README.

## Non-goals

- Indexes of projects whose server last started before this change: no path was remembered for them, so neither command finds them until the server starts once more.
- Deleting anything under `~/.cache/JetBrains` that the server did not report.
- Retrying a failed delete. A failure is reported, and the restart goes on.

## Constraints

- No new runtime dependency.
- Follow existing patterns: `M.restart` in `kotlin/init.lua` for stop-then-start, `tests/lsp_spec.lua` for checks.
- Headless tests never touch the real `stdpath("cache")` or `~/.cache/JetBrains`: they use temp directories.
- Run limits: at most 3 verify rounds, at most $0 on paid runs

## Approach

Pushback: the larger framing was taken. `:DroidCleanWorkspace` misses the indexes, and the fix reuses the remembered path, so both ship together.

In `lua/droid/lsp/kotlin/init.lua`: `M._remember_index_dir(c, ws)`, `M._known_index_dir(ws)`, `M._deletable(dir)`, and `M.clear_cache()`. `on_init` calls `M._remember_index_dir(c, ws)` with the start's cwd-based `ws`. `clear_cache` mirrors `M.restart` with the delete between stop and start. In `lua/droid/lsp/init.lua`: register `:DroidLspClearCache`, and extend `M.clean_workspace` to delete each remembered index before the cache.

## Alternatives considered

- Fold the delete into `:DroidCleanWorkspace` only. One command, but it wipes every project and does not restart, so a broken index in one project costs a full wipe and a manual restart.
- Recompute the index path from the hash in the workspace name. The server owns that layout and can change it. Rejected for the reported path.

## Testing

Headless checks in `tests/lsp_spec.lua` (`nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`) for goals 1 to 4, and `stylua --check lua tests`. Goal 5 by reading the diff.

## Open questions

N/A: every question was answered in the run's decision log.
