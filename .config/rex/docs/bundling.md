# Bundling: sending a viewer to another Rex host

When the source pane lives on another Rex host, the viewer has to run there, but that host may not have these dotfiles. `ui.command(viewer, args, remote)` in [lib/ui.lua](../lib/ui.lua) packs everything the viewer needs into the command that opens the split. Rex carries it; SSH is not involved.

```mermaid
flowchart LR
  subgraph here["Your machine (Rex action)"]
    src["ui.lua + lib/ui/*.lua<br/>viewer.lua<br/>plugin *.lua / *.py<br/>lib/dot/*"]
    pack["ui.command(…, remote)<br/>JSON payload → chunks"]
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
| `files` | every `.lua`/`.py` beside the viewer (except `init.lua`), plus `lib/dot/**` as `dot/…` | Written to the cache folder for helper processes and `dofile` |
| `options` | the viewer's arguments | `rex.args` |

## How it travels

- The payload is JSON, split into arguments of at most 64 KiB (`part1=~…~`, cut on UTF-8 boundaries) because Rex parses each argument separately.
- `rex do -e <bootstrap>` on host B joins the parts, decodes them, rebuilds the toolkit and starts the viewer.
- `ui.plugin_dir()` on B writes `files` once into `~/.cache/rex/plugins/<hash>/`, named by a hash of the contents, so later opens reuse it. Helper processes then run from there: `lua …/store.lua`, and the backend as `python3 …/backend <plugin> …`.
- `ui.relaunch` reuses the same bundle when a viewer reopens itself, for example to show another page.

## Costs and limits

- The whole bundle is sent on **every open**, a few hundred KB. Only the file cache on B is reused.
- Compiled modules do not travel. Helpers use only `python3`'s standard library, so nothing needs installing on B.
- Interpreters do not travel: host B needs `python3` for Python helpers and `lua` for Lua helpers.

## Planned

The [Python backend](backend.md) rides the same bundle: one SHA-named zipapp, written to B's backend cache only when that SHA is missing.
