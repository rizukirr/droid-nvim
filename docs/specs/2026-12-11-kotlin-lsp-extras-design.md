---
title: kotlin-lsp-extras
date: 2026-12-11
status: approved
---

# kotlin-lsp-extras: Design

## Problem

Four parts of the kotlin-lsp protocol that the reference client handles are missing from droid-nvim. The installed server, 271.3588.0, was checked for each by scanning its jars and by running it:

- The DAP request `intellij/threadDump` (with the `supportsThreadDumpRequest` capability) is in the server, and droid has no way to send it.
- When a folder has both Gradle and Maven, the server sends `intellij/workspaceImportStatus` with an `ambiguousBuildSystem` folder and asks through `window/showMessageRequest` ("Use Gradle", "Use Maven", "Configure…"). A dismissed prompt leaves the import blocked with no word from droid. A reload makes the server ask again, and an answer then starts the import (observed). Sending `buildTools` in the reload does not unblock it (observed).
- The server sends `intellij/workspaceImportState` when an import cycle ends, with `phase` (`FINISHED`, `FAILED`, `CANCELLED`), an optional `message`, and `folders[].status` (`BLOCKED` for the case above). droid ignores it, so a progress that `intellij/importLog` opened stays open when no `succeeded` or `failed` log line comes.
- The server request `intellij/editOptions` (enabled by `capabilities.experimental.editOptions`) shows a form for the options of a fix or inspection. droid does not declare it, so those fixes are not offered.

## Goals

1. `:DroidThreadDump` sends `intellij/threadDump` with an empty object to the current nvim-dap session and opens the answer's `text` in a new scratch buffer split. It warns and does nothing when nvim-dap is missing, when there is no session, or when the session lacks `supportsThreadDumpRequest`. An error answer or an answer without `text` gives `Cannot get the thread dump: <reason>`. Criterion: headless tests with a stub `dap` module see the buffer lines for a good answer, and a warning for a session without the capability.
2. droid handles `intellij/workspaceImportStatus`: for each folder with `reason = "ambiguousBuildSystem"` and `dismissed = true`, it warns once, naming the folder and the candidates and pointing to `:DroidLspRefresh`. A later status for that folder with `dismissed = false` resets it, so the next dismissal warns again. Criterion: a headless test sees one warning for two dismissed statuses in a row, and a second one after a `dismissed = false` status.
3. droid handles `intellij/workspaceImportState`: a non-empty `message` goes to the import log, and an import progress that is still open ends with `Project import cancelled` for `CANCELLED`, `Project import failed, see :DroidLspLog` for `FAILED`, `Project import paused until a build tool is chosen` for `FINISHED` with a `BLOCKED` folder, and `Project import complete` otherwise. With no open progress it reports nothing. Criterion: a headless test with a stub client and `$/progress` handler sees each end message, and nothing when no progress is open.
4. droid declares `editOptions` and answers `intellij/editOptions` with a menu: Apply (`okLabel`), one entry per editable field showing its current value and any `errors` message, and Cancel (`cancelLabel`). Choosing a field edits it: checkbox toggles; string, expandableString and number ask with `vim.ui.input` (a number that does not parse is sent as the string); dropdown and radio groups ask with `vim.ui.select`; stringList is comma-separated; multiSelector toggles elements until Done and sends 0-based indexes; table edits rows as `cell | cell`, adds rows, and an empty row deletes it, then sends each column as its own list and drops all-blank rows. Containers (group, horizontalStack, tabSet, checkboxPanel and the children of checkboxes and radios) are flattened, and separator and settingLink are skipped. Apply answers `{ values = <all values> }`, Cancel or a dismissed menu answers an empty object. Criterion: headless tests run the handler in a coroutine with scripted `vim.ui` answers and check the flattened fields, an applied checkbox and number edit, a table row added, and the empty-object cancel.
5. README documents `:DroidThreadDump` in the debugging section. Criterion: grep README.

## Non-goals

- Hot swap (`intellij/hotSwap`): the installed server has neither the request nor `supportsHotSwapRequest`.
- The `buildTools` initialization option and a build-tool setting: observed not to unblock a reload, and the server's own prompt covers the choice.
- The live preview of `intellij/editOptions` (`previewEditOptions`) and the enabled state of children under an unchecked checkbox.
- A stringList item or table cell that holds a comma or `|` respectively.

## Constraints

- No new runtime dependency. nvim-dap stays optional and is required only inside `:DroidThreadDump`.
- Follow existing patterns: handlers in `kotlin/init.lua` and `kotlin/extensions.lua`, import progress through `sync.lua`'s `report`, `tests/lsp_spec.lua` for checks.
- Run limits: at most 3 verify rounds, at most $0 on paid runs

## Approach

Pushback: the smaller framing was taken. Hot swap is out because the installed server cannot do it, so nothing could verify it.

`dap.lua` gains `M._thread_dump_lines` and `M.thread_dump`, and `commands.lua` registers `:DroidThreadDump`. `sync.lua` gains `M.on_import_status` and `M.on_import_state`, wired in the kotlin_ls handlers. A new `kotlin/edit_options.lua` holds the form: pure helpers (`_fields`, `_rows`, `_set_rows`, `_show_value`), the prompt loop `run`, and `handler`. Prompts wait through the coroutine Neovim runs server requests in (`runtime/lua/vim/lsp/rpc.lua`, `vim.schedule(coroutine.wrap(...))`). `extensions.lua` declares the capability and registers the handler.

## Alternatives considered

- A buffer form for `editOptions` that the user edits and writes. It handles tables and lists in one view, but needs a parser and a write hook. Rejected for the menu, which reuses `vim.ui` and any picker the user has.
- A `:DroidChooseBuildTool` command with its own `vim.ui.select`. The server keeps the choice from its own prompt, and droid has no message that carries the choice, as `buildTools` showed. Rejected for pointing to the reload.

## Testing

Headless checks in `tests/lsp_spec.lua` (`nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`) and `stylua --check lua tests`. Goal 5 by grep. Real-server runs where possible during verify.

## Open questions

N/A: every question was answered in the run's decision log.
