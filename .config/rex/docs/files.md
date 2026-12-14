# Files

A file manager for local and SSH directories, with a Git view. **Ctrl+Space F** opens it beside the focused pane, at that pane's directory. A pane running plain `ssh` opens the remote shell's directory.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions (`open_files`, `open_files_tree`, agent `files_list`/`info`/`copy`/`move`/`open`/`reveal`), page-key forwarding |
| `browser.lua` | Rex | The viewer: tabs for Files, Git Log, Worktrees and a GitHub/GitLab tab; search; detail pane |
| `commander.lua`, `directory_panes.lua`, `transfer_ui.lua` | Rex | Two-pane operations across panes and hosts |
| `location.lua` | Rex | One argv and metadata protocol for local and SSH locations (`fs.command`, `fs.run`) |
| `operations.lua`, `archive.lua` | Rex → sh | Copy, move, remove and archives as POSIX shell pipelines on the owning host |
| `preview.lua`, `file_panes.lua` | Rex → sh | Text preview, directory preview, opening files in Leaf or `$EDITOR` panes |
| `watch.lua` | Rex | Change detection: `inotifywait` locally on Linux, otherwise mtime polling |
| `places.lua` | Rex → sh | Bookmarks in `$XDG_STATE_HOME/rex/files/places` on the viewer's host |
| `hosted.lua` + `hosted.py` | Rex → Python | Pull requests, issues and CI through `gh`/`glab` |
| `find.py` | Python (local) | Path search under the current root |
| `agent.lua` | Rex | Plain tables for the agent actions |

## Placement today

```mermaid
flowchart LR
  v["browser.lua (viewer)"] --> loc["location.lua fs.command"]
  loc -->|"local: argv"| here["this machine"]
  loc -->|"ssh: ui.host.command → ssh … sh -c &lt;script&gt;"| box["SSH host"]
  v -->|"hosted.lua: python3 hosted.py / python3 -c &lt;hosted.py&gt; over ssh"| gh["gh / glab"]
  v -->|"python3 find.py"| here
```

| Placement | Viewer runs | Listings and operations | Hosted (gh/glab) |
|---|---|---|---|
| Local | here | local commands | `python3 hosted.py` |
| Rex host | there | commands there | `python3 <cache>/hosted.py` there |
| Plain SSH | here | `sh -c` scripts over SSH | `python3 -c <hosted.py>` over SSH |

Remote hosts need `sh`, plus `python3` for the GitHub/GitLab tab.

## Planned

`hosted.py`, `find.py` and the shell scripts (listing, info, preview, archive, copy) become the `files` package of the [Python backend](backend.md). Viewers keep their Lua and call operations by name.
