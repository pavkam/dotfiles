# Rex plugins: architecture

These plugins add **Files**, **Notes**, **Activity**, **Browser**, **Mac Apps** and **Agent Tasks** to [Rex](https://www.superlogical.com/rex/docs). This folder explains where each part runs and how code travels to other hosts.

Start here, then read the page for the part you are changing.

| Page | What it covers |
|---|---|
| [Runtimes](runtimes.md) | Where plugin code runs and what each runtime can do |
| [Placement](placement.md) | Local panes, panes on another Rex host, and plain SSH panes |
| [Bundling](bundling.md) | How a viewer and its helpers travel to another Rex host |
| [Backend](backend.md) | The Python backend, deployed by SHA and called per request |
| [dot.sys](dot-sys.md) | The Lua library for processes, files and external tools |
| [Testing](testing.md) | The test suites and how to run them |
| Plugins | [Files](files.md) · [Notes](notes.md) · [Activity](activity.md) · [Browser](browser.md) · [Mac Apps](mac-apps.md) · [Agent Tasks](tasks.md) |

The toolkit that draws every viewer has its own guide: [lib/ui/README.md](../lib/ui/README.md).

## The big picture

A plugin has two halves: **Lua that runs inside Rex** (the part you see) and **work that runs on the machine a pane is on** (the part that reads data).

```mermaid
flowchart LR
  subgraph rex["Rex (built-in Lua 5.1)"]
    glue["init.lua<br/>actions, keys, panes"]
    viewer["viewer.lua + lib/ui<br/>the app in a pane"]
    dot["lib/dot<br/>dot.sys + dot.tools"]
    glue --> viewer
    viewer --> dot
    glue --> dot
  end
  subgraph host["The pane's machine: this one, another Rex host, or an SSH host"]
    helpers["Python backend<br/>one module per plugin"]
    tools["Programs<br/>git, ps, gh, flock, …"]
    data[("Data<br/>files, boards, notes")]
    helpers --> tools
    helpers --> data
  end
  dot -- "run a command<br/>(directly, over Rex, or over SSH)" --> helpers
```

- **Plugin code is Lua inside Rex.** `init.lua` registers actions and key bindings and opens panes. Each pane runs a **viewer**, a full-screen app built on [lib/ui](../lib/ui/README.md). Rex's Lua cannot load C modules, so viewers reach the operating system by running programs ([Runtimes](runtimes.md)).
- **Work happens where the data is.** A viewer reads data by running a helper on the pane's machine, which can be this machine, another Rex host or an SSH host ([Placement](placement.md)).
- **Code travels to other hosts.** A viewer for another Rex host is bundled and sent by Rex with the backend ([Bundling](bundling.md)). An SSH host receives the backend once per version, cached by SHA ([Backend](backend.md)).

## Where things run

| The pane is… | The viewer runs | Data is read by | Code reaches the host by |
|---|---|---|---|
| on this machine | this machine's Rex | local commands | the disk |
| on another Rex host | that host's Rex | commands on that host | the Rex bundle |
| a plain `ssh host` session | this machine's Rex | the backend over SSH | shipped once per version by SHA |

## Direction

The shared [Python backend](backend.md) handles requests for data on the pane's machine. Each plugin has a package with a request on stdin and a reply on stdout. It runs from disk or the Rex bundle and travels over SSH as one zipapp named by its SHA-256. It needs only `python3` on the far side.

[Mac Apps](mac-apps.md) runs a Swift adapter on the Mac hosting the pane. It needs an ongoing connection to ScreenCaptureKit and direct access to the pane's terminal for Kitty images.

Lua stays the language of everything inside Rex: glue, viewers, the toolkit and `lib/dot`.
