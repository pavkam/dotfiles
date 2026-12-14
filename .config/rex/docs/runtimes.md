# Runtimes

Plugin code runs in three different places. Knowing which one a file runs in tells you what it can use.

```mermaid
flowchart TB
  subgraph A["1 · Rex's built-in Lua"]
    a1["init.lua, sidebars.lua, lib/sidebar.lua"]
    a2["viewer.lua, files/browser.lua, lib/ui"]
    a3["lib/dot (rex backend)"]
  end
  subgraph B["2 · Plain lua with luaposix"]
    b1["tasks/store.lua and its modules"]
    b2["lib/dot (posix backend)"]
  end
  subgraph C["3 · Helpers on the pane's machine"]
    c1["Python: hosted.py, store.py, find.py, history.py"]
    c2["sh scripts: listings, process samples, ports"]
  end
  A -- "rex.exec (argument list)" --> B
  A -- "rex.exec, or ssh via ui.host" --> C
```

## 1. Rex's built-in Lua

Everything a Rex pane or action runs: each plugin's `init.lua` (loaded at startup by `sidebars.lua`), every viewer (`rex do viewer.lua`) and the `lib/ui` toolkit.

- **Language:** Lua 5.1 with Rex's API: `rex.action`, `rex.bind`, `rex.exec` and `rex.exec.start`, `rex.block.call`, `rex.session`, `rex.json` and `rex.sleep`.
- **No C modules.** `package.cpath` is empty, so luaposix and LuaFileSystem cannot load. Plain `io` and `os` work: open, read, write, rename, remove and `getenv`.
- **Reaching the system** means `rex.exec(argv)`. Always pass an argument list; never `sh -c` for something Lua or a single program can do. Use [dot.sys](dot-sys.md), which answers lookups such as `PATH`, the OS name, uid and hostname without starting a process.
- **Background work:** `rex.exec.start` returns a job with `write`, `close_stdin`, `running`, `wait`, `kill` and `pid`. Its output arrives only at `wait()`, so a viewer cannot hold a streaming conversation with a process. Each request is a process that answers and exits.
- **Where it runs:** on the Rex server that owns the pane. For a pane on another Rex host, the viewer runs on **that** host ([Bundling](bundling.md)).

## 2. Plain lua with luaposix

Standalone processes that a plugin starts. Today this is only the Tasks backend (`tasks/store.lua` and its modules): the board database, locks, the reminder clock and cross-host transport.

- **Language:** the system `lua` (5.3 or later) with [luaposix](https://github.com/luaposix/luaposix), installed by `install.sh` into `.config/rex/rocks` and found by `tasks/rocks.lua`.
- **Reaching the system:** system calls through [dot.sys](dot-sys.md)'s posix backend, which covers `fork`/`exec` with timeouts, `lstat`, `mkdir`, `fsync`, `mkstemp` and locks through `flock(1)`/`lockf(1)`.
- **Limitation:** luaposix is a compiled module. It cannot be sent to another machine, so this runtime only works where the dotfiles (or luaposix) are installed. This is why the Tasks backend is planned to move to Python ([Backend](backend.md)).

## 3. Helpers on the pane's machine

Code that runs wherever the data is, often a machine that has only standard tools.

- **The Python [backend](backend.md)** (`.config/rex/backend`), standard library only: Notes today, the other plugins as they move. Over SSH it is shipped once per version and cached by SHA.
- **Python helpers not moved yet:** `files/hosted.py` (GitHub/GitLab activity), `files/find.py` (path search) and `browser/history.py` (URL history in SQLite). Over SSH they are sent inline as `python3 -c <source>`.
- **Shell scripts**, POSIX `sh`, sent as `sh -c <script>`: Files listings and file info, archive and copy pipelines, Activity's process, CPU and network samples, and port scans.
- **Requirement on the far side:** `sh`, plus `python3` for the Python helpers. Nothing else is installed.

## Which runtime does a file use?

| File | Runtime |
|---|---|
| `plugins/*/init.lua`, `sidebars.lua`, `lib/sidebar.lua` | Rex |
| `plugins/*/viewer.lua`, `files/browser.lua` and the modules they load, `lib/ui*` | Rex |
| `plugins/tasks/store.lua` and the modules it requires | plain lua + luaposix |
| `plugins/*/*.py` | Python on the pane's machine |
| `lib/dot/*` | both Lua runtimes (backend chosen at run time) |
