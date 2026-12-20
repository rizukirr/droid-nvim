---
title: CI workflow
date: 2026-12-20
status: approved
---

# CI workflow: Design

## Problem

Nothing checks a pull request. The two spec files and the formatter only run when someone remembers to run them.

## Goals

1. The workflow starts on every pull request and on every push to main, and on no other push. Criterion: the parsed `on` block holds `pull_request` with no filters and `push` limited to the branch `main`, and actionlint exits 0.
2. Both spec files run on Neovim v0.11.0, the oldest version the README supports, and on the current stable release. Criterion: the workflow's own `run` steps, executed locally in order for each matrix entry, exit 0.
3. A broken spec file turns the run red, and does not hide the result of the other spec file. Criterion: with a failing check added to one spec file, that file's `run` step exits non-zero, and the second spec step carries a condition that lets it run after a failure.
4. Badly formatted Lua turns the run red. Criterion: the stylua `run` steps exit 0 on the repo, and non-zero once a badly formatted Lua file is added.

## Non-goals

- Testing on macOS or Windows.
- Testing against Neovim nightly.
- Changes to the spec files, the plugin code or the README.
- Branch protection settings on GitHub.

## Constraints

- No third-party actions. Only `actions/checkout`.
- The workflow token is read-only: `contents: read`.
- StyLua is pinned to v2.7.0.
- No Co-Authored-By and no generated-by lines in any commit or pull request.
- Run limits: at most 3 verify rounds, at most $0 on paid runs.

## Approach

One file, `.github/workflows/ci.yml`, with two jobs. `tests` runs a matrix of Neovim v0.11.0 and stable, downloads the official release archive, and runs each spec file as its own step with the command written at the top of that file. `stylua` downloads the pinned release and runs `stylua --check .`.

Pushback outcome: no simpler framing, the requirement is already minimal.

## Alternatives considered

- Marketplace actions for Neovim and StyLua. A few lines shorter, but each adds outside code that runs on every pull request.
- One job, one Neovim version. The smallest file, but it leaves the README's version floor untested, and a spec failure would hide the formatter result.

## Testing

actionlint checks the workflow. The `run` steps are taken from the parsed file and executed locally, on the repo as it is and on broken copies outside the repo. The pull request itself is the first real run.

## Open questions

N/A: every question is settled above.
