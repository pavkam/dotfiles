# Bundling: sending a viewer to another Rex host

When the source pane lives on another Rex host, the viewer has to run there, but that host may not have these dotfiles. `ui.command(viewer, args, remote)` in [lib/ui.lua](../lib/ui.lua) packs everything the viewer needs into the command that opens the split. Rex carries it; SSH is not involved.

```mermaid
flowchart LR
  subgraph here["Your machine (Rex action)"]
    src["ui.lua + lib/ui/*.lua<br/>viewer.lua<br/>plugin *.lua / *.py<br/>lib/dot/* + backend/"]
    pack["ui.command(…, remote)<br/>JSON → zlib → Base64 → chunks"]
    src --> pack
  end
  pack -- "rex do -e &lt;bootstrap&gt; parts=N part1=~…~ …" --> boot
  subgraph there["Host B (Rex)"]
    boot["bootstrap: rebuild toolkit<br/>(loadstring, package.preload for dot.*)"]
    cache[("~/.cache/rex/plugins/&lt;hash&gt;/<br/>helper files")]
    run["viewer.lua runs on B"]
    boot --> run
    run -- "ui.plugin_dir() writes once" --> cache
    run -- "rex.exec: python3 / lua helpers" --> cache
  end
```

## What goes into the bundle

| Part | Contents | Used as |
|---|---|---|
| `toolkit` | `ui.lua`, each `lib/ui` module as a function, `lib/dot` modules under `__dot` | Rebuilt with `loadstring`; `dot.*` registered in `package.preload` |
| `viewer` | the viewer's source | Called with the rebuilt `ui` |
| `files` | every `.lua`/`.py` beside the viewer (except `init.lua`), `lib/dot/**` as `dot/…` and the Python backend sources | Written to the cache folder for helper processes and `dofile` |
| `options` | the viewer's arguments | `rex.args` |

## How it travels

- The sending machine compresses the JSON with zlib and Base64-encodes it. Each argument carries up to 64 KiB of ASCII data (`part1=~…~`).
- `rex do -e <bootstrap>` on host B joins the parts, decodes and decompresses them, rebuilds the toolkit and starts the viewer. Both ends use the Python 3 standard library.
- `ui.plugin_dir()` on B writes `files` once into `~/.cache/rex/plugins/<hash>/`, named by a hash of the contents, so later opens reuse it. The backend then runs from there as `python3 …/backend <plugin> …`.
- `ui.relaunch` reuses the same bundle when a viewer reopens itself, for example to show another page.

## Costs and limits

- Rex sends the entire split in one control message on **every open**. Splitting the command into arguments addresses the per-argument size limit. Compression keeps the full request under Rex's 1 MiB limit. The [Files action test](../tests/files_actions.lua) reserves headroom for the event wrapper and longer paths.
- Compiled modules do not travel. Helpers use only `python3`'s standard library, so nothing needs installing on B.
- Interpreters do not travel: host B needs `python3` for Python helpers and `lua` for Lua helpers.

## Planned

The [Python backend](backend.md) rides the same bundle: one SHA-named zipapp, written to B's backend cache only when that SHA is missing.
