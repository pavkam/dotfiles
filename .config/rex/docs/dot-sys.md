# dot.sys and dot.tools

`lib/dot` is how Lua plugin code reaches the operating system and external tools without a shell. It loads in both Lua runtimes and picks the right backend itself.

```mermaid
flowchart TB
  plugin["plugin code"] --> tools["dot.tools.*<br/>lock · sha256 · clipboard · tty · git · inotify"]
  plugin --> sys["dot.sys"]
  tools --> sys
  sys -->|"inside Rex (or no luaposix)"| rexb["rex backend<br/>plain Lua + rex.exec(argv)"]
  sys -->|"plain lua + luaposix"| posixb["posix backend<br/>fork/exec, lstat, fsync, mkstemp"]
```

## Using it

```lua
local sys = require("dot.sys")
local here = sys.at()                     -- this machine, best backend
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

## Backends

| | rex | posix |
|---|---|---|
| When | inside Rex, a test's fake `rex`, or plain Lua without luaposix | plain `lua` with luaposix |
| `run` | `rex.exec(argv, opts)` | `fork`/`exec` with pipes and `poll`. `timeout` sends SIGTERM to the process group, then SIGKILL 2 s later |
| `which` | `PATH` plus `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, by reading files | same, checking the executable bit |
| `sysname`, `hostname`, `uid` | `/proc` and system files, a program only as a fallback | `uname()`, `geteuid()` |
| `mkdir` | `mkdir -p`, or `install -d -m` with a mode | `mkdir(2)` with parents and mode |
| `list` | `ls -1A` | `readdir` |
| Also | `start` (background job), `sleep` | `spawn`, `run_all` (parallel), `detach`, `lstat`/`stat`, `realpath`, `tempfile`, `create_new`, `fsync`, `with_umask`, `utc_stamp` |

## Tools

| Module | Wraps |
|---|---|
| `dot.tools.lock` | `flock(1)` / `lockf(1)`: an exclusive lock held by a helper process, compatible with older Tasks clients |
| `dot.tools.sha256` | `sha256sum` / `shasum -a 256` for many files in one process |
| `dot.tools.clipboard` | macOS pasteboard (JXA via `osascript`), `wl-copy`/`wl-paste`, `xclip`, `xsel` |
| `dot.tools.tty` | `stty -F`/`-f /dev/tty` |
| `dot.tools.git` | git queries with `--no-optional-locks` |
| `dot.tools.inotify` | `inotifywait` |

## Loading

- Inside Rex, `lib/ui.lua` adds `lib/` to `package.path`. In a bundled viewer it registers `dot.*` in `package.preload` ([Bundling](bundling.md)).
- A plain lua process adds `../../lib` to `package.path` itself. (The Tasks store, once the main user, is now in the [Python backend](backend.md).)
- `install.sh` links `lib/dot` into `~/.config/rex/lib`.
