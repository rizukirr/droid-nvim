# CI workflow: Implementation Plan

**Spec:** docs/specs/2026-12-20-ci-workflow-design.md
**Goal:** Run both spec files and the stylua check on every pull request and every push to main.
**Architecture:** One workflow file with two independent jobs. `tests` runs both spec files on two Neovim versions. `stylua` checks formatting.

## Global constraints

- No third-party actions. Only `actions/checkout`.
- The workflow token is read-only: `contents: read`.
- StyLua is pinned to v2.7.0.
- No Co-Authored-By and no generated-by lines in any commit or pull request.

### Task 1: CI workflow file → verify: `/tmp/droidci.a1ke/al/actionlint .github/workflows/ci.yml` exits 0

**Blocked by:** none

**Files:**
- Create: `.github/workflows/ci.yml`

- [ ] Step 1: Create `.github/workflows/ci.yml` with exactly this content:

```yaml
name: CI

on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read

jobs:
  tests:
    name: Specs (Neovim ${{ matrix.nvim }})
    runs-on: ubuntu-latest
    timeout-minutes: 10
    strategy:
      fail-fast: false
      matrix:
        # v0.11.0 is the oldest version the README supports.
        nvim: [v0.11.0, stable]
    steps:
      - uses: actions/checkout@v7
      - name: Install Neovim
        env:
          NVIM_VERSION: ${{ matrix.nvim }}
        run: |
          curl -fsSL --retry 3 -o "$RUNNER_TEMP/nvim.tar.gz" "https://github.com/neovim/neovim/releases/download/$NVIM_VERSION/nvim-linux-x86_64.tar.gz"
          tar xzf "$RUNNER_TEMP/nvim.tar.gz" -C "$RUNNER_TEMP"
          echo "$RUNNER_TEMP/nvim-linux-x86_64/bin" >> "$GITHUB_PATH"
      - name: Android spec
        run: nvim --headless -u NONE --cmd "set rtp+=." -l tests/android_spec.lua
      - name: LSP spec
        if: ${{ !cancelled() }}
        run: nvim --headless -u NONE --cmd "set rtp+=." -l tests/lsp_spec.lua

  stylua:
    name: StyLua
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - uses: actions/checkout@v7
      - name: Install StyLua
        run: |
          curl -fsSL --retry 3 -o "$RUNNER_TEMP/stylua.zip" https://github.com/JohnnyMorganz/StyLua/releases/download/v2.7.0/stylua-linux-x86_64.zip
          unzip -q "$RUNNER_TEMP/stylua.zip" -d "$RUNNER_TEMP/stylua"
          echo "$RUNNER_TEMP/stylua" >> "$GITHUB_PATH"
      - name: Check formatting
        run: stylua --check .
```

- [ ] Step 2: Run `/tmp/droidci.a1ke/al/actionlint .github/workflows/ci.yml`
- [ ] Step 3: Commit that file alone with the message `ci: run the specs and stylua on pull requests and main`
