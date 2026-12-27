# Runtimes

Plugin code runs inside Rex and on the machine that owns the pane.

```mermaid
flowchart TB
  subgraph A["1 · Rex's built-in Lua"]
    a1["init.lua, sidebars.lua, lib/sidebar.lua"]
    a2["viewer.lua, files/browser.lua, lib/ui"]
    a3["lib/dot (rex backend)"]
  end
  subgraph C["2 · The Python backend on the pane's machine"]
    c1["Python backend: notes, files, browser, activity, host"]
  end
  A -- "dot.backend: rex.exec, or ssh via ui.host" --> C
```

## 1. Rex's built-in Lua

Everything a Rex pane or action runs: each plugin's `init.lua` (loaded at startup by `sidebars.lua`), every viewer (`rex do viewer.lua`) and the `lib/ui` toolkit.

- **Language:** Lua 5.1 with Rex's API: `rex.action`, `rex.bind`, `rex.exec` and `rex.exec.start`, `rex.block.call`, `rex.session`, `rex.json` and `rex.sleep`.
- **No C modules.** `package.cpath` is empty, so luaposix and LuaFileSystem cannot load. Plain `io` and `os` work: open, read, write, rename, remove and `getenv`.
- **Reaching the system** means `rex.exec(argv)`. Always pass an argument list; never `sh -c` for something Lua or a single program can do. Use [dot.sys](dot-sys.md), which answers lookups such as `PATH`, the OS name, uid and hostname without starting a process.
- **Background work:** `rex.exec.start` returns a job with `write`, `close_stdin`, `running`, `wait`, `kill` and `pid`. Its output arrives only at `wait()`, so a viewer cannot hold a streaming conversation with a process. Each request is a process that answers and exits.
- **Where it runs:** on the Rex server that owns the pane. For a pane on another Rex host, the viewer runs on **that** host ([Bundling](bundling.md)).

## 2. The Python backend on the pane's machine

Code that runs wherever the data is, often a machine that has only standard tools.

- **The Python [backend](backend.md)** (`.config/rex/backend`), standard library only: Notes, Files, Browser, Activity, Agent Tasks and the toolkit's host probes. Over SSH it is shipped once per version and cached by SHA.
- **Pane commands**, not data work: the editor, Leaf and directory-pane launchers start an interactive program in a pane.
- **Requirement on the far side:** `python3`. Nothing is installed by hand.

## 3. Native Mac window capture

[Mac Apps](mac-apps.md) uses Swift for ScreenCaptureKit and AppKit. The Lua viewer sends commands to the adapter's stdin while the adapter writes to the pane's terminal. The Mac that runs the viewer needs the adapter sources and the Xcode Command Line Tools.

## Which runtime does a file use?

| File | Runtime |
|---|---|
| `plugins/*/init.lua`, `sidebars.lua`, `lib/sidebar.lua` | Rex |
| `plugins/*/viewer.lua`, `files/browser.lua` and the modules they load, `lib/ui*` | Rex |
| `backend/**/*.py` | Python on the pane's machine |
| `plugins/mac_apps/*.swift` | Native executable built by `plugins/mac_apps/adapter` on the Mac |
| `lib/dot/*` | Rex |
