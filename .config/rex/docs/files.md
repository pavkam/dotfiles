# Files

A file manager for local and SSH directories, with a Git view. **Ctrl+Space F** opens it beside the focused pane, at that pane's directory. A pane running plain `ssh` opens the remote shell's directory.

**Ctrl+Space G** opens Git Log directly. In Files it switches the current pane to Git Log. Outside a working tree it shows a notice and leaves the layout unchanged.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions (`open_files`, `open_git_log`, `open_files_tree`, agent `files_list`/`info`/`copy`/`move`/`open`/`reveal`), page-key forwarding |
| `browser.lua` | Rex | The viewer: tabs for Files, Git Log, Branches, Worktrees (when it opens beside a pane) and GitHub or GitLab; search; detail panes |
| `commander.lua`, `directory_panes.lua`, `transfer_ui.lua` | Rex | Two-pane operations across panes and hosts |
| `location.lua` | Rex | Locations, addresses and the transport: `fs.command`/`fs.run` for plain argv, `fs.backend_command`/`fs.backend_run` for the Files backend on the location's machine |
| `operations.lua`, `archive.lua` | Rex | Orchestrate copy, move, replace, remove and archives as backend steps on each host |
| `file_panes.lua` | Rex | Properties, text and hex readers, opening files in Leaf or `$EDITOR` panes |
| `watch.lua` | Rex | Change detection: `inotifywait` locally on Linux, otherwise `files mtimes` polling |
| `places.lua` | Rex | Bookmarks in `$XDG_STATE_HOME/rex/files/places` on the viewer's host |
| `hosted.lua` | Rex | Pull requests, issues and CI tab |
| `agent.lua` | Rex | Plain tables for the agent actions |
| `backend/rexbackend/files/` | Python, on the files' machine | Everything that reads or changes files: see below |

## Backend

The `files` package of the [Python backend](backend.md) runs on the machine that holds the files. It uses `python3 <backend> files …` here or on another Rex host and the SHA-named zipapp over SSH.

Path suggestions use the [shared form field](../lib/ui/README.md#forms-and-dialogs). The toolkit reads literal Host aliases from the viewer's OpenSSH config and included files and adds hosts from Files history and open panes. For a remote path, it streams the read-only `rexbackend/_completion.py` helper to `python3 -` over noninteractive SSH. Typing a path never installs a backend on a new host. Directory pickers restrict matches to directories. Copy As and other file paths also include files.

| Module | Commands | Used by |
|---|---|---|
| `listing.py` | `list`, `search`, `info`, `count`, `mtimes`, `peek`, `hexdump`, `cat`, `locate`, `anchor` | `location.lua`, `watch.lua`, `file_panes.lua` |
| `ops.py` | `op <step>`: `temp`, `identify`, `identity`, `inspect`, `check-types`, `check-file`, `same-device`, `shared`, `copy-local`, `tar-pack`, `tar-unpack`, `pipe`, `fingerprint`, `detach`, `publish`, `rename-publish`, `snapshot`, `replace-commit`, `touch`, `symlink`, `chmod`, `remove`, `delete`, `discard`, `unlock` | `operations.lua`, `location.lua` |
| `archive.py` | `archive stage`, `archive pack`, `archive members`, `archive unpack` | `archive.lua` |
| `places.py` | `places read`, `places set` | `places.lua` |
| `find.py`, `hosted.py` | `find` (JSON path search), `hosted` (gh/glab) | `browser.lua`, `hosted.lua` |

- **Listings** keep a framed byte format so a cut reply is detected: `files\0`, then `<mode> <size> <mtime> <uid> <gid> <dir>\0<relative path>\0` per entry, then `end <count> <bytes>\0`. Paths stay raw bytes; the viewer escapes them only for display. `os.scandir` streams large directories; a root that cannot be read fails before any frame.
- **Operations** stay steps, not one big request. `operations.lua` decides the order, verifies, and rolls back; every step works on one host and never follows a symbolic link. A move across volumes copies, compares `fingerprint` digests of both trees, detaches the source, publishes, and only then removes the original.
- **System tools** stay where they define the format: `tar` (and `bsdtar` for zip) for archives and transfers, `sftp`'s `lsetstat` as the last `chmod` fallback. The head of a file for the preview is a plain `head -c` argv.
- **Kept as shell:** pane launchers, which start an interactive program rather than read data: the `$EDITOR` launcher, the remote Leaf preview (it streams `files cat` into a temporary file and opens it), directory pane launches, and the argument decoder for non-UTF-8 names in split requests.

## Copy dialog

**F5** offers existing Files panes and **Enter path** (Alt+N). Without peers
it starts in the directory field. Copy and Copy As show the source and selected
items on the left, with the destination on the right. At 50 columns or less
the source moves above the field. The dialog uses 50×30 through 100×70 cells,
shrinking to fit smaller panes. **From** shows the common parent of the marked
items. The rows show paths relative to that folder, so sibling folders appear
by name and files in different directories remain distinguishable. Page Up,
Page Down or the wheel scrolls the list. The count below it shows how many
items are out of view. For a fixed pane, use the arrows and Enter
to review an item's full paths. The plugin checks the pane identity before
writing. For a typed path, Tab accepts a suggestion.

Progress replaces suggestions in the same dialog. The source list follows the
current item and marks each result with ✓ or ×. Errors stay open for review.

The [shared operation component](../lib/ui/README.md#keep-work-in-the-dialog)
runs the same staged copy steps through a yielding executor. The meter counts
selected roots, including a whole directory as one item. Cancellation waits
for the current command, stops the queue and discards unpublished results.
Already published copies stay in place. Only successes lose their marks.

## Copying between hosts

```mermaid
flowchart LR
  ops["operations.lua (Rex)"]
  subgraph here["this machine"]
    pipe["files op pipe"]
  end
  subgraph a["source host"]
    pack["files op tar-pack"]
  end
  subgraph b["destination host"]
    unpack["files op tar-unpack"]
  end
  ops -->|"same host: files op copy-local"| b
  ops -->|"different hosts"| pipe
  pipe -->|"ssh … stdout"| pack
  pipe -->|"ssh … stdin"| unpack
  pack -. "tar stream" .-> unpack
```

Both ends speak tar on stdin and stdout. Between two hosts, the local backend starts both backend commands (each one SSH or local) and connects them with a pipe, so the archive goes directly between their file descriptors and either side's failure fails the copy. Both SSH clients use this machine's OpenSSH configuration and the pane's ssh options.

## Placement

| Placement | Viewer runs | Listings and operations | Hosted (gh/glab) |
|---|---|---|---|
| Local | here | `python3 <backend> files …` | the same |
| Rex host | there | the bundled backend there | the same |
| Plain SSH | here | `ssh … python3 -c <boot> <sha> files …` (first contact uploads the blob) | the same |

Remote hosts need `python3` and `tar`.
