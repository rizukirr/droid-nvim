---
title: Render a Compose preview from Neovim
date: 2026-12-20
status: approved
---

# Render a Compose preview from Neovim: Design

## Problem

Seeing a Compose `@Preview` takes Android Studio or a device. android-cli has `android preview render`, which draws one without either, but it needs the preview's compiled name and the right module and variant typed by hand.

The proof the task asked for came first. On a throwaway app made by `android create` in `/tmp/droid-preview-proof`, android-cli 1.1.17123800 rendered `MainScreenPreview` to a 1080 x 2400 PNG with 626 colours, with no device and no Android Studio running. The task goes ahead.

## Goals

1. `:DroidPreview` with the cursor on a preview function's annotations, signature or body renders that function and opens the picture with `vim.ui.open`. Observed by running the command in Neovim against the sample app with the real CLI.
2. It finds the function's compiled name in these cases: top level, inside nested classes, and in a file with `@file:JvmName`. Observed by a check in `tests/android_spec.lua`.
3. A function that gives several pictures asks which one to open. Observed by a check in the spec file and against the sample app.
4. A failure says why: a build error fills the quickfix list with every error, a crash names the exception and its line and opens no picture, and other failures show the CLI's reason. Observed by checks in the spec file.
5. A module without a `debug` variant asks for the variant once and remembers it for the session. Observed by a check in the spec file and against a flavored copy of the sample app.
6. With no preview function at the cursor, an unsaved file, or no android-cli, it says so and starts no build. Observed by a check in the spec file.
7. The README and `:checkhealth droid` name the command. Observed by a search for the name in both files.

## Non-goals

- A list of the module's previews to pick from. That is the next task.
- Showing the picture inside Neovim, or refreshing it on save.
- Previews in Java files or in test source sets.

## Constraints

- Neovim 0.11 and later, no new dependency.
- `stylua --check .` passes.
- No Co-Authored-By and no generated-by lines in any commit or pull request.
- Run limits: at most 3 verify rounds, at most $0 on paid runs

## Approach

One new module, `lua/droid/preview.lua`, and one command. It reads the buffer's text to find the function and its compiled name, then runs `android preview render --daemon --format=json --fqn=<name>` in the module's folder. The CLI works out the Gradle project from that folder.

Pushback: no simpler framing, the requirement is already minimal.

Decisions, each from a run against the sample app:

- `--daemon` is on. A repeat render took 1.2 seconds with it and 6 without. The daemon exits by itself after 10 minutes.
- Build errors are read from the log file the CLI names. With 40 errors its stderr had 2 and the log had 40.
- Release variants are left out of the variant question, because the CLI refuses to render them.
- A picture that comes with an error is not opened. The daemon returns a blank one when a preview crashes.
- The file has to be saved first, because the CLI builds what is on disk and an old picture would mislead.
- A new `:DroidPreview` stops the one still running, so a stuck build never blocks the command.
- Several pictures open through `vim.ui.select`, since a preview can give dozens.

## Alternatives considered

- Ask `android preview list` for the compiled name. It is exact, but it adds a second build step to every render.
- Ask kotlin-lsp for the function at the cursor. It makes previews depend on an optional server that has to finish an import first.
- Use treesitter. The Kotlin parser is not bundled with Neovim, so a text reader would still be needed as a fallback.

## Testing

Checks in `tests/android_spec.lua` use a fake `android` script. A run in Neovim against the sample app with the real CLI covers the whole path, with a stand-in `xdg-open` that records the picture it was given.

## Open questions

N/A: none left.
