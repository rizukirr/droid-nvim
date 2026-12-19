---
title: test-runner
date: 2026-12-19
status: approved
---

# test-runner: Design

## Problem

droid cannot run or debug a JVM unit test from the editor (issue #17). kotlin-lsp 271.3588.0 offers Run Test and Debug Test lenses when asked, but its own launch asks Gradle for `:app:debugUnitTestClasses`, a task Android projects do not have, so it fails in the projects droid is for.

## Goals

1. Run Test and Debug Test lenses show above test classes and test methods, also in a file opened during the first import. Criterion: in a real-server run on a project with no cache, the lenses appear in the buffer without an edit, and `_init_options` carries `runTestCodeLens = true`.
2. Running a lens runs that test through Gradle's test task in the droid panel. Criterion: on a Kotlin JVM project and on an Android app module, the panel shows PASSED, FAILED and SKIPPED lines for a class with one of each.
3. Debugging a lens stops at a breakpoint inside the test. Criterion: on both projects nvim-dap reports a breakpoint stop on the line set.
4. `:DroidTest` runs the test method around the cursor, else the class around it, else the first class of the file. `:DroidTest debug` debugs it. Criterion: spec checks on each of the three cases, and one real-server run.
5. `:DroidTestLast` runs the last test again in the same mode. Criterion: a spec check that the same arguments are used.
6. Failed tests go to the quickfix list on the line of the test that failed, and one message gives the counts. Criterion: on both projects the list holds the failing test with its file and line.
7. Clear messages instead of silence: nvim-dap missing, device tests (`androidTest`), no test found, and unsaved changes. Criterion: spec checks on the messages.
8. Stopping a run with `:DroidGradleStop` ends the test and its nvim-dap session, and says only that it stopped. Criterion: a real-server debug run stopped at a breakpoint leaves no test JVM and no session, with no message about results.

## Non-goals

- Tests that need a device or an emulator.
- Maven, Bazel and other non-Gradle projects.
- Running through the server's launch, and parsing `##teamcity` messages.
- Coverage, and a test tree view.

## Constraints

Run limits: at most 3 verify rounds, no paid runs

- No new dependency. nvim-dap stays optional and is needed only to debug.
- No change in the project: the Gradle settings come from an init script in the plugin, passed on the command line.
- Gradle 7.6 or later, for the `--rerun` option.
- No attribution lines in commits.

## Approach

A lens or the cursor names a test. droid turns the module name into a Gradle task (`debugUnitTest` becomes `testDebugUnitTest`, any other source set is its own task) and runs `gradlew -I <init script> :module:task --rerun --tests <filter>` in the panel through `buffer.run_task`. The init script makes Gradle print results, and opens a debug port when droid asks for one. When Gradle prints that the JVM is listening, droid attaches nvim-dap through its Kotlin adapter. At the end droid reads the XML results of the task for the counts and the quickfix list, and `droid.stacktrace` finds the source files.

The test at the cursor comes from `intellij.jvm.discoverTestsInFile` and `textDocument/documentSymbol`. It does not ask for lenses, since Neovim 0.13 cancels other lens requests on each refresh.

Pushback outcome: the request named the server's launch and a `##teamcity` parser. A probe showed that launch fails on Android, so both are dropped for one Gradle path.

## Alternatives considered

- The server's launch for JVM modules and Gradle for Android: live results in the debugger, but two paths and a parser to keep for the same outcome.
- The server's launch only, as JetBrains' plugin does: fails on Android modules.

## Testing

Headless checks in `tests/lsp_spec.lua` for the pure parts and the messages. Real-server runs on a scratch JVM project and a scratch Android app.

## Open questions

N/A: the probes answered them.
