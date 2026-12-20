---
title: Pick a Compose preview from a list
date: 2026-12-20
status: approved
---

# Pick a Compose preview from a list: Design

## Problem

`:DroidPreview` only works with the cursor in a preview function. Anywhere else it says there is none, so the user has to find and open the preview's file first.

## Goals

1. With the cursor outside a preview function, `:DroidPreview` lists every preview function of the module the file belongs to, once each, and renders and opens the one picked. Observed by a check in `tests/android_spec.lua` and by running the command in Neovim against the sample app with the real CLI.
2. It works from any saved file in the module, including a build script. Observed by the same check and run.
3. A function that has another annotation, such as `@OptIn`, but no preview leads to the list too. Observed by a check in the spec file and against the sample app.
4. A module without a `debug` variant asks for the variant once, whether listing or rendering comes first. Observed against a flavored copy of the sample app.
5. A module without previews, a failed build, an unsaved file, a buffer without a file and a file outside any module each get a message that says so. Observed by checks in the spec file and against the sample app.
6. With the cursor in a preview function the command still renders it straight away. Observed by the existing checks, which still pass.
7. The README describes the list. Observed by reading it.

## Non-goals

- Previews of other modules.
- Keeping the list between runs.

## Constraints

- Neovim 0.11 and later, no new dependency.
- `stylua --check .` passes.
- No Co-Authored-By and no generated-by lines in any commit or pull request.
- Run limits: at most 3 verify rounds, at most $0 on paid runs.

## Approach

`lua/droid/preview.lua` runs `android preview list --format=json` in the module's folder, shows the names with `vim.ui.select`, and hands the pick to the renderer that is already there. Listing and rendering share one function that runs the CLI, stops the run before it, and handles failed builds and missing variants.

Pushback: no simpler framing, the requirement is already minimal.

- The CLI reads compiled classes, so it finds custom preview annotations and gives the exact compiled names. It took 1.5 to 4 seconds on the sample app.
- The list shows even with one preview in it, because the user asked for a list and did not point at that preview.
- The CLI says when a function it was told to render has no preview annotation. That answer opens the list.

## Alternatives considered

- Scan the module's Kotlin files for `@Preview`. It is instant, but it misses custom annotations, which may live in a library.
- Ask kotlin-lsp for the previews. It depends on an optional server that has to finish an import first.

## Testing

Checks in `tests/android_spec.lua` use the fake `android` script. A run in Neovim against the sample app with the real CLI covers the whole path.

## Open questions

N/A: none left.
