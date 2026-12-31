# Backend

> **Status:** done. Notes, Files, Browser, Activity, Agent Usage, Agent Tasks, Mesh, the start menu and the toolkit's host probes run on it.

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
| Lua, installed (Tasks until December 2026) | these dotfiles, `lua`, luaposix |
| Lua, shipped | `lua` and luaposix (a compiled module that cannot be shipped) |
| Lua, shipped, pure | `lua`, but processes would go through the shell and there are no locks or `fsync` |
| **Python, shipped** | **`python3` only**, whose standard library has `os`, `fcntl.flock`, `subprocess`, `json`, `hashlib` and `os.fsync` |

## Protocol

- **Invocation:** `python3 <blob> <plugin> <op> [args…]`, with a JSON request on stdin and a JSON reply on stdout. The exit code is 0 for a reply, non-zero with a message on stderr for an error.
- **Per request, not a daemon.** Rex jobs cannot read output before a process exits (see [Runtimes](runtimes.md)), and a start costs about 30 ms plus one round trip on a shared SSH connection. A batch operation can answer several reads at once when a viewer needs it.
- **Locks** use `fcntl.flock`, the same kind of lock as `flock(1)` and `lockf(1)`, so old and new clients can share a board during the switch.

## Layout

| Path | Role |
|---|---|
| `backend/__main__.py` | Entry point: `python3 <backend> <plugin> <args…>` |
| `backend/rexbackend/` | One module or subpackage per plugin, each with `main(args)`: `notes`, `files/`, `browser`, `activity`, `agent_usage/`, `start_menu`, `tasks/`, `mesh/` (also a daemon, see [Mesh](mesh.md)), `host` (toolkit probes). Any public module is a plugin; there is no registry |
| `backend/boot.py` | The small bootstrap sent with every SSH request |
| `backend/build.py` | Builds the shippable zipapp |
| `backend/tests/` | Python tests: each plugin module, the boot protocol, a reproducible build |
| `lib/dot/backend.lua` | The Lua runner plugins call: `backend.run(target, plugin, args, opts)` runs a request; `backend.command(target, plugin, args)` returns the argv for callers that start the process themselves (`rex.exec.start`, `ui.search_json`), after `backend.ensure` checks the far side once per host (`boot.py --check`, uploading when missing). In a viewer, `backend.run(backend.through(target, exec), …)` runs every step, also the build and the upload, on the `exec` of a query, mutation or effect, so the input loop stays free. `backend.request(target, plugin, args, opts)` is the same as a function of `exec`, for `ui.search_json` |

## Deploy

| Placement | Runs | How the code gets there |
|---|---|---|
| Local | `python3 ~/.config/rex/backend <plugin> …` (a folder with `__main__.py`) | the checkout, linked by `install.sh`. No build step |
| Another Rex host | `python3 <plugin cache>/backend <plugin> …` | the `backend/*.py` files ride in the [Rex bundle](bundling.md) with the plugin's files |
| SSH host | `ssh host python3 -c <boot.py> <sha> <plugin> …` | `build.py` makes a reproducible zipapp named by its SHA. The first request returns 75, the runner uploads the blob once (base64 on stdin), `boot.py` checks the SHA and writes `~/.cache/rex/backend/<sha>.pyz`, and the request is retried |

```mermaid
sequenceDiagram
  participant P as Plugin (Lua, dot.backend)
  participant H as SSH host (boot.py)
  P->>H: python3 -c boot <sha> notes default add
  alt blob cached
    H-->>P: reply (exec <sha>.pyz)
  else first contact
    H-->>P: exit 75 rex-backend-missing
    P->>H: python3 -c boot <sha> --install  (base64 blob on stdin)
    H-->>P: 0 (SHA checked, written atomically)
    P->>H: python3 -c boot <sha> notes default add
    H-->>P: reply
  end
```

- Each request sends about 1.5 KB (`boot.py` and the SHA) instead of the helper's whole source.
- The same sources always build the same SHA. A changed backend gets a new SHA, so it installs itself on next use.
- The cache folder is private (`0700`). Blobs unused for 30 days are removed when a new one is installed.

## Migration order

1. ~~Build tooling, bootstrap and the `dot.backend` runner. First backend: Notes.~~ Done.
2. ~~Files (search, hosted activity, listings, info, previews, operations, archives, places), Browser (history, listeners, tunnel cleanup), Activity (samples, process passes, ports), toolkit host probes.~~ Done. Commands that start an interactive program in a pane (the editor, Leaf, directory panes) stay as pane commands.
3. ~~Agent Tasks: the Lua store moves to the backend. Viewers keep their Lua; the board format stays the same.~~ Done: boards are byte-identical, peers ship the zipapp by SHA, and luaposix is no longer installed.
