---
title: kotlin-lsp-sync
date: 2026-12-11
status: approved
---

# kotlin-lsp-sync: Design

## Problem

The kotlin-lsp reference client in `external/kotlin-lsp` speaks parts of the server protocol that droid-nvim does not: the `intellij/superDeclarations` request (Go to Super), the `runMainCodeLens` init option with its `intellij.jvm.runMain` lens command, and the `completion.caseSensitivity` init option. The installed server, 271.3588.0, supports all three (verified by the strings in its jars). The default `suppress_when_annotated` rule for `@Composable` carries a comment that says kotlin-lsp has no Compose support, which 271.3588.0 no longer matches (LSP-920 is fixed there).

## Goals

1. `:DroidGoToSuper` sends `intellij/superDeclarations` with `{ textDocument, positions = { cursor }, enclosing = true }` for the current buffer. With no target it notifies `No super declarations found`. With one target it jumps to it. With several it offers them in `vim.ui.select`. `MethodNotFound` notifies `Go to Super needs a newer kotlin-lsp`. Criterion: a headless test calls the result handler with zero, one and two targets and observes the notify, the jump and the select.
2. The kotlin_ls init options carry `runMainCodeLens = true`. Criterion: a headless test of `M._init_options` sees the key.
3. kotlin_ls has a client command `intellij.jvm.runMain`. Given `{ mainClass, uri, noDebug, tool }` it starts nvim-dap with a launch configuration `{ type = "intellij_gradle" when tool is "gradle", else "intellij_jvm"; request = "launch"; name = last segment of mainClass; mainClass; file = path of uri; tool when given; noDebug }`. When nvim-dap is missing it notifies a warning and does nothing. When nvim-dap has no adapter for the type, it registers droid's adapter for that type first. Criterion: a headless test builds the configuration from lens arguments and checks each field, both tools.
4. New config `lsp.kotlin.code_lens` (default true) turns on `vim.lsp.codelens` for buffers kotlin_ls attaches to. Criterion: the option is in `config.lua` defaults and the LspAttach autocmd enables code lens only when the option is not false.
5. New config `lsp.kotlin.completion_case_sensitivity` (default nil, one of `"none"`, `"firstLetter"`, `"all"`). When set, the init options carry `completion = { caseSensitivity = <value> }`. When nil, no `completion` key is sent. Criterion: a headless test of `M._init_options` for both cases.
6. The comment above the default `suppress_when_annotated` rule says kotlin-lsp 271.3588.0 fixed the false positive and the rule stays for older servers. Criterion: the comment text in `config.lua`.
7. README lists `:DroidGoToSuper` and the two new options. Criterion: grep README.

## Non-goals

- The `intellij/stopServer` comment in `kotlin/init.lua`: the installed server has no handler, so the comment stays true.
- `intellij/editOptions`, hot swap, thread dump, `intellij/workspaceImportState`, clear caches, `projects` and `buildTools` passthrough.
- Bazel run-main lenses: droid has no Bazel debug type.

## Constraints

- No new runtime dependency. nvim-dap stays optional and is required only when a lens runs.
- Follow existing patterns: `related_tests.lua` for the request and picker, the inlay-hint LspAttach autocmd for code lens, `tests/lsp_spec.lua` for checks.
- Neovim 0.12+ APIs only (the repo targets them already: `client:request`, `vim.lsp.config`).
- Run limits: at most 3 verify rounds, at most $0 on paid runs

## Approach

Pushback: item 2 of the request (update the stopServer comment) was dropped, because the installed server jars contain no `intellij/stopServer` string. Smaller scope accepted.

Extend existing modules. A new `lua/droid/lsp/kotlin/super_declarations.lua` mirrors `related_tests.lua`, reusing its `_label` for the picker. `lua/droid/lsp/dap.lua` gains `M._run_main_config(args)` (pure) and `M.run_main(command)` (requires nvim-dap with pcall at call time). `kotlin/init.lua` passes the run-main command through the `commands` field of `vim.lsp.config`, adds the two init options in `M._init_options`, and adds the code lens autocmd beside the inlay-hint one. `config.lua` gets the two options and the comment. `commands.lua` registers `:DroidGoToSuper`.

## Alternatives considered

- A new `droid.lsp.kotlin.lenses` module holding the run-main handler and code lens setup. It keeps `dap.lua` free of nvim-dap entirely, but splits launch-config knowledge (types, tool mapping) across two files. Rejected for the extra file.
- Register `intellij.jvm.runMain` in the global `vim.lsp.commands`. It would also fire for other servers that emit the same name. Rejected for the per-client `commands` field.

## Testing

Headless checks in `tests/lsp_spec.lua`, run with `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua`: Go to Super result handling (goal 1), init options (goals 2, 5), run-main configuration (goal 3). Goals 4, 6, 7 are checked by reading the diff.

## Open questions

N/A: every question was answered in the run's decision log.
