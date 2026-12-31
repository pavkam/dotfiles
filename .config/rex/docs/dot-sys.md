# dot.sys and dot.tools

`lib/dot` is how Lua plugin code inside Rex reaches the operating system and external tools without a shell, and how it runs the [Python backend](backend.md) (`dot.backend`). Work on a pane's machine belongs in that backend; `dot` covers what Rex-side code itself needs.

```mermaid
flowchart TB
  plugin["plugin code"] --> tools["dot.tools.*<br/>clipboard · tty · inotify"]
  plugin --> sys["dot.sys"]
  plugin --> be["dot.backend<br/>runs the Python backend here or over SSH"]
  tools --> sys
  sys --> rexb["rex backend<br/>plain Lua + rex.exec(argv)"]
```

## Using it

```lua
local sys = require("dot.sys")
local here = sys.at()                     -- this machine
here:which("git")                         -- absolute path or nil; no process
here:run({ "git", "status" }, { timeout = 5 })
--> { ok = true, code = 0, stdout = "...", stderr = "" }

-- A plugin that was handed its own rex (or a test's fake) runs through it:
local through = sys.bind(rex)
```

Rules:
- Commands are **argument lists**. Nothing in `dot` builds a shell string.
- Tool knowledge (flags, output formats, which variant exists on macOS) lives in a `dot.tools` module, not in plugin code.
- Results match `rex.exec`'s shape on every backend.

## The backend

| | |
|---|---|
| When | inside Rex or with a test's fake `rex`. In plain Lua (toolkit tests) lookups work and commands answer that they need Rex |
| `run` | `rex.exec(argv, opts)` |
| `which` | `PATH` plus `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, by reading files |
| `sysname`, `hostname`, `uid` | `/proc` and system files, a program only as a fallback |
| `known_sysname`, `known_hostname` | files only, or nil. They never start a program, so a frame can ask. A Mac has no file with its name |
| `mkdir` | `mkdir -p`, or `install -d -m` with a mode |
| `list` | `ls -1A` |
| Also | `start` (background job), `sleep` |

## Tools

| Module | Wraps |
|---|---|
| `dot.tools.clipboard` | macOS pasteboard (JXA via `osascript`), `wl-copy`/`wl-paste`, `xclip`, `xsel` |
| `dot.tools.tty` | `stty -F`/`-f /dev/tty` |
| `dot.tools.inotify` | `inotifywait` |

## Loading

- Inside Rex, `lib/ui.lua` adds `lib/` to `package.path`. In a bundled viewer it registers `dot.*` in `package.preload` ([Bundling](bundling.md)).
- Plain-Lua tests add `lib/` to `package.path` themselves.
- `install.sh` links `lib/dot` into `~/.config/rex/lib`.
