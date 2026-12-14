# Backend (planned)

> **Status:** design agreed, not built yet. Today's helpers are described in [Runtimes](runtimes.md).

Every plugin's work on the pane's machine moves into **one Python backend**: a zipapp with one package per plugin, named by its SHA-256, deployed to each host once and run per request. Lua stays inside Rex: glue, viewers, the toolkit and `lib/dot`.

```mermaid
flowchart LR
  subgraph rex["Rex (Lua)"]
    v["viewer / init.lua"]
    r["dot.backend runner"]
    v --> r
  end
  r -- "local: python3 &lt;blob&gt; …" --> L["this machine"]
  r -- "Rex host: blob inside the Rex bundle" --> R["host B"]
  r -- "SSH: ssh box python3 ~/.cache/rex/backend/&lt;sha&gt;.pyz …" --> S["box"]
  subgraph blob["rex-backend-&lt;sha&gt;.pyz"]
    main["__main__: &lt;plugin&gt; &lt;op&gt;"]
    pk["packages: tasks · notes · files · activity · browser"]
    lib["shared: processes, files, locks, git, json"]
    main --> pk --> lib
  end
  L & R & S --> blob
```

## Why Python

| Backend as… | Remote host must have |
|---|---|
| Lua, installed (Tasks today) | these dotfiles, `lua`, luaposix |
| Lua, shipped | `lua` and luaposix (a compiled module that cannot be shipped) |
| Lua, shipped, pure | `lua`, but processes would go through the shell and there are no locks or `fsync` |
| **Python, shipped** | **`python3` only**, whose standard library has `os`, `fcntl.flock`, `subprocess`, `json`, `hashlib` and `os.fsync` |

## Protocol

- **Invocation:** `python3 <blob> <plugin> <op> [args…]`, with a JSON request on stdin and a JSON reply on stdout. The exit code is 0 for a reply, non-zero with a message on stderr for an error.
- **Per request, not a daemon.** Rex jobs cannot read output before a process exits (see [Runtimes](runtimes.md)), and a start costs about 30 ms plus one round trip on a shared SSH connection. A batch operation can answer several reads at once when a viewer needs it.
- **Locks** use `fcntl.flock`, the same kind of lock as `flock(1)` and `lockf(1)`, so old and new clients can share a board during the switch.

## Build

- `install.sh` builds `rex-backend-<sha>.pyz` with `python3 -m zipapp` from `.config/rex/backend/` and writes a manifest (`backend.json`: `{ sha, path }`) that Lua reads.
- The SHA covers the whole archive, so any change gives it a new name.

## Deploy

| Placement | How the blob gets there |
|---|---|
| Local | already on disk |
| Another Rex host | inside the [Rex bundle](bundling.md), written to `~/.cache/rex/backend/<sha>.pyz` on B when missing |
| SSH host | a fixed bootstrap runs `~/.cache/rex/backend/<sha>.pyz`. If it is missing, the bootstrap exits with a reserved code, the runner sends the blob once on stdin, the bootstrap writes it atomically and checks its SHA, and the request runs |

- The runner remembers which host has which SHA, so a normal request is one round trip.
- The cache folder is private (`0700`), and old blobs are pruned by age.
- Shell scripts that remain (if any) use the same cache, named `<sha>.sh`.

## Migration order

1. Build tooling, bootstrap and the `dot.backend` runner. First backend: Notes (`store.py`), which already runs locally and remotely.
2. Files (`hosted.py`, `find.py`, then the listing, info, archive and copy scripts), Browser (`history.py`), Activity (process, port and network samples).
3. Agent Tasks: the Lua store moves to the backend. Viewers keep their Lua; the board format stays the same.
