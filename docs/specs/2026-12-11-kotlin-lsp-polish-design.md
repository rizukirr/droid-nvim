---
title: kotlin-lsp-polish
date: 2026-12-11
status: approved
---

# kotlin-lsp-polish: Design

## Problem

Four rough edges found while testing droid against kotlin-lsp 271.3588.0:

1. A failed Gradle import sends its stack trace through `intellij/importLog`. `sync.on_import_log` reports the last non-blank line of each message as progress, so the progress display streams `at org.gradle...` frames.
2. Stopping the kotlin server while a debug session runs leaves the debugged program running. Observed: a Gradle debug session from the Debug lens, then the kotlin client stopped (what `:DroidLspRestart`, `:DroidLspClearCache` and the other droid stop paths do). The program and the Gradle client process were still running 50 seconds later and had to be killed. A plain `:qa` does not show this, because nvim-dap ends its sessions on exit, and `dap.terminate()` with the server up stops the program within 5 seconds.
3. `:DroidThreadDump` in the first seconds of a Gradle debug session, before Gradle starts the program, fails with "Cannot get the thread dump: canceled". The session is still open. The same request a few seconds later succeeds. The reference client shows nothing for "canceled", which it reads as a stopped session.
4. The README's Android section says go-to-definition across files, find-references and workspace symbols may not work for Android projects. Observed with 271.3588.0 on a minimal AGP 9.4.1 app: definition of `MainViewModel()` in `MainActivity.kt` jumps to `MainViewModel.kt`, references of `greet` find the call in `MainActivity.kt`, and workspace symbol search finds `MainViewModel`. The section also quotes an upstream README line that now says "Android Gradle Plugin (experimental)".

## Goals

1. Stack frames never become the progress label. A message whose non-blank lines are all stack frames (lines matching optional whitespace then `at `, or `... N more`) sends no progress report. A message with other lines uses the last non-frame line. Failure, success and the log buffer behave as before. Criterion: a `tests/lsp_spec.lua` check feeding such messages through `on_import_log` and reading the `$/progress` calls passes.
2. droid ends its own debug sessions before it stops the kotlin client. Every nvim-dap session whose configuration type is `intellij_jvm`, `intellij_gradle` or `intellij_debugger` gets a `disconnect` request with `terminateDebuggee = true`, and `M.stop` waits up to 3 seconds for the answers before stopping clients. nvim-dap is never required by this: only an already loaded `dap` module is used. Criteria: a `tests/lsp_spec.lua` check with a stub `package.loaded.dap` passes, and a real-server run that starts a Gradle debug session and runs the kotlin stop path finds no process of the debugged program 20 seconds later.
3. A thread dump answered with "canceled" while the session is still open tells the user the program may still be starting and to try again. "canceled" on a closed session shows nothing. Other errors read as before. Criterion: a `tests/lsp_spec.lua` check with a stub session passes for all three cases.
4. The README's Android section matches what 271.3588.0 was observed to do: cross-file go-to-definition, find-references and workspace symbols move from "may not work" to "works", the workarounds that only answered those three go, and the upstream quote is the current line. Criterion: `grep` finds none of the three items under "What may not work".

## Non-goals

- Ending debug sessions when the user stops the client outside droid, such as `:lsp stop`.
- Any change to the Compose and KMP line, which was not tested.
- Ending the Gradle daemon or the Kotlin compile daemon, which Gradle keeps on purpose.

## Constraints

- Tests run headless: `nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua` and `tests/android_spec.lua`, and `stylua --check lua tests` passes.
- Real-server runs use temporary XDG_CACHE_HOME and XDG_STATE_HOME under the scratchpad.
- No new dependency.
- Run limits: at most 3 verify rounds, at most fill on paid runs

## Approach

Pushback: no simpler framing, each item is one small change in one file. Item 2 was narrowed by experiment from "terminate leaves processes" to "stopping the server mid-session leaves processes".

1. In `sync.on_import_log`, pick the label from the last non-blank line that is not a stack frame. With none, skip the progress call. The `append` to the log is unchanged.
2. In `dap.lua`, add `M.end_sessions(timeout_ms)` that walks `package.loaded.dap.sessions()`, sends `disconnect` with `terminateDebuggee = true` to sessions of droid's types, and `vim.wait`s for the answers. `kotlin.M.stop` calls it first. Disconnect is the request nvim-dap's own exit path uses, and the experiment showed it stops the program.
3. In `dap.thread_dump`'s error path, branch on the message "canceled" and `session.closed`.
4. Edit the README section.

## Alternatives considered

- For item 2, an `LspDetach` autocmd would also catch `:lsp stop`, but it fires when any buffer detaches, and telling a stopping client from a closed buffer needs private client state. droid's own stop path is where droid knows it is stopping the server.
- For item 1, dropping all multi-line messages from progress loses the useful "BUILD FAILED" lines.

## Testing

Spec checks for goals 1 to 3, a real-server run for goal 2, `grep` for goal 4, both spec files and stylua.

## Open questions

N/A: experiments settled them.
