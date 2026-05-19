---
name: drive-ide
description: Use when running a continuous improvement loop on the Neovim IDE codebase — scans for raw vim.* calls, non-reactive patterns, and quality gaps, creates GitHub issues, and fixes existing ones in parallel. Invoke with /drive-ide or when the user says "drive the IDE".
---

# Drive IDE

## The Iron Law: Abstraction Layers

This codebase has **three layers**. Code in outer layers must NEVER call into inner layers directly — only through the abstraction boundary.

```
┌──────────────────────────────────────────────────────────┐
│  LAYER 3: Extensions + Toolkit components               │
│  (extensions/, toolkit/)                                │
│  Use IDE classes + named hooks ONLY. Zero vim.* calls.  │
├──────────────────────────────────────────────────────────┤
│  LAYER 2: IDE Abstraction Classes                       │
│  (Buffer.lua, Window.lua, LspManager.lua, Git.lua, …)  │
│  Own ALL vim.* calls. Wrap them completely.             │
├──────────────────────────────────────────────────────────┤
│  LAYER 1: Neovim internals                              │
│  (vim.api.*, vim.fn.*, vim.cmd, autocmds, vim.bo/wo)   │
│  NEVER visible outside Layer 2.                         │
└──────────────────────────────────────────────────────────┘
```

**A raw `vim.*` call in an extension or toolkit is ALWAYS a bug, no exceptions.**

The abstraction classes are the contract. When you need to do something vim-level, add it to the right class — don't reach past it.

| Raw Neovim (Layer 1) | IDE Abstraction (Layer 2) |
|---------------------|--------------------------|
| `vim.api.nvim_create_autocmd` | `ctx:hook()`, `useAutoCmd` |
| `vim.api.nvim_buf_set_keymap` | `ctx:keymap()`, `useKeymap` |
| `vim.api.nvim_set_hl` | `Highlight` class, `ctx:highlight()` |
| `vim.bo` / `vim.wo` / `vim.opt` | `buf:option()`, `win:option()`, `IDE.config` |
| `vim.schedule` / `vim.defer_fn` | `Timer.defer()`, `useEffect` cleanup |
| `vim.fn.*` / `vim.cmd` | `Shell`, `Buffer`, `Window`, `IDE.fs` |
| `vim.lsp.buf_request` (broadcast) | `client:request()` (targeted) |
| `vim.diagnostic.open_float` | `buf:lsp():show_diagnostic()` |
| `vim.fn.getcwd()` | `IDE.fs:cwd()` |
| `vim.fn.fnamemodify()` | `IDE.fs:basename()`, `IDE.fs:dirname()` |
| `io.open()` | `IDE.fs:read()`, `IDE.fs:write()` |
| `nvim_buf_set_name` | `buf:set_name()` |
| Manual float window setup | `ManagedFloat`, toolkit components |

## Reactive Architecture

All state changes flow through signals. This is mandatory, not aspirational.

### Signal contract:
1. **Core classes EMIT** `IDEXxx` User autocmds when state changes
2. **Named hooks in `hooks.lua`** are the ONLY subscription interface for function components
3. **`ctx:on('IDEXxx', fn)`** is the equivalent for OOP extensions
4. **`ctx:hook(event, fn)`** is the LAST RESORT escape hatch for vim events with no IDE signal

### Current IDE signals (must be used, never the raw vim event):
| Raw vim event | IDE signal | Hook |
|---------------|-----------|------|
| `DiagnosticChanged` | `IDEDiagnosticsChanged` | `useDiagnosticsChanged` |
| `LspAttach` (pre-init) | `IDELspAttached` | `useLspAttached` |
| `LspAttach` (post-init) | `IDELspReady` | `useLspReady` |
| `LspDetach` | `IDELspDetached` | — |
| `RecordingEnter` | `IDEMacroRecordingStarted` | `useMacroRecording` |
| `RecordingLeave` | `IDEMacroRecordingDone` | `useMacroRecording` |
| `DirChanged` | `IDEWorkspaceChanged` | `useWorkspaceChanged` |
| `WinEnter` | `IDEWindowEnter` | `useWindowEnter` |
| `WinLeave` | `IDEWindowLeave` | `useWindowLeave` |
| `BufAdd`/`BufEnter` | `IDEBufferChanged` | `useBufferList` |
| after git diff | `IDEGitChanged` | `useGitChanged` |
| colorscheme | `IDEThemeChanged` | `useTheme` |
| marks mutated | `IDEMarksChanged` | — |
| qflist mutated | `IDEQuickFixChanged` | — |
| treesitter ready | `IDETreesitterReady` | — |

**Missing a signal?** File a `drive-ide` issue AND add it. Don't work around it with raw autocmds.

### Predictability violations to hunt:
- `Buffer.current()` called AFTER `getchar()`, `input()`, or any async gap — capture BEFORE
- `Window.current()` in an LSP callback — capture `origin_win` at call time, pass through
- `Timer.debounce` result not stored → can't cancel → leaks uv handle on extension unregister
- Per-buffer timer in `_buf_timers[bufnr]` not stopped on `BufDelete`
- Extension registering a `BufEnter`/`TextChanged` hook when `CursorHold` is the correct pattern
- `vim.wait(N, fn)` spinning loop — use async callback with `vim.schedule`
- Signal emitted BEFORE state is committed (listeners see stale state)
- Signal emitted AFTER related cleanup (listeners access freed resources)

## Test Requirements (MANDATORY each turn)

Every fix must have behavioral tests. **The tests must run clean before the fix is committed.**

### Test structure (`lua/ide/tests/`):
```
tests/
  harness/
    runner.lua       — ctx:suite(), ctx:test(), ctx:assert_*() — isolated per file
    ide_harness.lua  — H.open_fix(), H.close_fix(), H.ensure_normal(), H.wait_for_lsp()
    e2e_harness.lua  — E.start_session() → isolated tmux+Neovim, Playwright-like
  unit/core/         — Buffer, Window, Timer, Marks, QuickFix, LSP, Git, Session, Treesitter
  unit/toolkit/      — Panel, Picker, Hooks, FileTree, KeyHint, Widgets
  integration/       — Cross-class tests with fixtures, extension lifecycle, regression
  e2e/               — Isolated tmux sessions: startup, which-key, menus, navigation
  run.lua            — Discovery + :IDETest command
```

### Rules:
- **500-line maximum per file** — split if you exceed it (no exceptions)
- Tests must call **real functions** and verify **real side effects** — no file inspection
- Use `ctx:assert_equal`, `ctx:assert_true`, etc. (NOT bare `assert()`)
- Tests go in the right category: pure unit → `unit/`, fixture-heavy → `integration/`, tmux → `e2e/`

### Running tests:
```
:IDETest             → unit + integration (must pass before any commit)
:IDETest unit        → unit/core + unit/toolkit only
:IDETest integration → integration/ only
:IDETest e2e         → isolated tmux E2E (requires tmux)
```

**Every drive-ide turn MUST end with `:IDETest` passing.** If tests fail, fix them before committing.

### Test file format:
```lua
-- unit/core/example_test.lua
return function(ctx)
    local H = require 'ide.tests.harness.ide_harness'
    ctx:suite('ClassName: behavior', function()
        ctx:test('method does X', function()
            local obj = require('ide.MyClass')()
            ctx:assert_true(obj:method(), 'method must return true')
        end)
    end)
end
```

## Multi-Agent Panel Review

Use the review angles in `reviews/angles/` (01–15) to run parallel Opus scanner agents. **Do NOT push findings to GitHub until all agents have reported** — check for duplicates first.

Process:
1. Read the angles from `reviews/angles/*.md`
2. Launch 2 agents per pair of angles, in parallel batches
3. Each agent: grep, Read source, verify at specific file:line, report findings
4. After ALL agents complete: deduplicate, then `gh issue create` for each unique finding
5. **Never create a GH issue based on a hypothetical** — must be real code at a real line

Issue format:
```
Title: [deep-review] component: one-line description
Labels: drive-ide, severity:high/medium/low, neovim:core/extension/toolkit

Body:
**File:Line:** lua/ide/...lua:NN
**Pattern:** exact violation found
**Severity:** high / medium / low
**Predictability impact:** how this breaks user-visible behavior
**Reactive fix:** what IDE abstraction should replace this
```

## Guardrails

- **Core class internals are allowed to use vim.\*** — `Buffer.lua`, `Window.lua` etc. ARE the abstraction layer
- **Extensions and toolkit: zero vim.\* calls** — every violation is a bug
- **Never fix and scan the same file in one iteration** — scan results become stale
- **Run tests before every commit** — `:IDETest` must pass
- **Add a follow-up GH issue** if you find a pattern that affects multiple files, but don't fix them all at once

## Exit Criteria

One drive-ide turn is complete when:
- Scanner agents have reported all findings
- GH issues are created (deduplicated)
- Fix agents have resolved 2-5 open issues
- `:IDETest` runs clean (all unit + integration pass)
- Commits are made with `Fixes #NNN` references
- Summary printed: N issues created, M issues fixed, K remaining
