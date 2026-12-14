# Placement: where a pane's work happens

Every plugin acts on a **source pane**, the terminal you focused when you opened it. That pane is in one of three places, and the plugin adapts to each. `ui.host.where(rex, block_id)` classifies a pane as `local`, `rex` (another Rex host), `ssh`, `container` or `unreachable`.

## 1. Local pane

```mermaid
sequenceDiagram
  participant A as Rex action (init.lua)
  participant V as Viewer (Rex Lua)
  participant H as Helper process
  A->>V: open a split: rex do viewer.lua
  loop each read or write
    V->>H: rex.exec(argv), JSON or text on stdin
    H-->>V: stdout (JSON), exit code
  end
```

Everything is on this machine. Helpers run as local processes.

## 2. Pane on another Rex host

The action runs on **your** machine (`ctx.server` is set), but the split must open on the other host, so the viewer runs there.

```mermaid
sequenceDiagram
  participant A as Rex action (your machine)
  participant R as Rex (host B)
  participant V as Viewer (host B)
  participant H as Helper (host B)
  A->>R: open split with rex do -e bootstrap + bundle
  R->>V: rebuild toolkit, write helpers to the cache, run viewer
  loop each read or write
    V->>H: rex.exec(argv) on host B
    H-->>V: stdout
  end
```

- Rex carries the code ([Bundling](bundling.md)). Host B needs Rex and the helpers' interpreters (`python3`; `lua` with luaposix for Tasks today). It does not need these dotfiles.
- Paths, programs and data are host B's.

## 3. Plain SSH pane

You typed `ssh box` in a local terminal. The other machine has no Rex, so the viewer stays **local** and sends commands over SSH.

```mermaid
sequenceDiagram
  participant V as Viewer (your machine)
  participant S as ssh (shared master connection)
  participant H as Helper on box
  V->>S: ui.host.exec(where, argv)
  S->>H: python3 -c boot.py SHA plugin args (backend cached by SHA)
  H-->>S: stdout
  S-->>V: result (failures classified)
```

- `ui.host.command` replays the pane's own SSH options, never prompts (`BatchMode`), and multiplexes through your live SSH master connection or a private one in `$XDG_RUNTIME_DIR/rex-ssh-<uid>`.
- `ui.host.classify` turns SSH failures into next steps (authentication, unreachable host, missing tool).
- Code travels as the [backend](backend.md): a small boot script plus the SHA of a zipapp that is uploaded once per version. Agent Tasks is the exception for now: it runs the store **installed** on the remote machine ([Agent Tasks](tasks.md)).
- Containers and nested SSH hops are layers that `ui.host.command` wraps around the command.

## How a plugin shows its placement

Every plugin shows the same route badge, from `ui.host.route` / `ui.host.segment` in [lib/ui/host.lua](../lib/ui/host.lua). `ui.host.mode(where)` decides the wording:

| Badge | Meaning |
|---|---|
| `Local` | Viewer and data on this machine (a host name follows when there's room) |
| `Rex → devbox` | The viewer was bundled to another Rex host and runs beside the data |
| `SSH → rigbox` | The viewer runs here and reaches the host with commands over SSH; nested hops and containers add `› inner` |
| `Local › SSH → rigbox` | Wide panes also show where the viewer runs |

Narrow panes drop the origin first and keep the arrow while the destination name still fits.

## Summary

| | Local | Another Rex host | Plain SSH |
|---|---|---|---|
| Viewer runs | here | there | here |
| Helpers run | here | there | there, over SSH |
| Code arrives | disk | Rex bundle | backend shipped once by SHA (Tasks: preinstalled) |
| Needs on the far side | — | Rex + interpreters | `sh`, `python3` (Tasks: dotfiles, `lua`, luaposix) |

With the planned [Python backend](backend.md), the "code arrives" row becomes "a SHA-named zipapp, deployed once" in every column, and the "needs" row becomes `python3`.
