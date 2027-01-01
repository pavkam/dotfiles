# Notes

**Ctrl+Space N** opens the list. Agents use `notes_add`, `notes_list` and `notes_read`.

Notes captures text on demand because [Rex only delivers events to scripts](https://www.superlogical.com/rex/docs/automate/lua-events).

- On a local Mac, **Ctrl+Space Enter** asks the client to copy the current selection and saves it only if the pasteboard revision changes.
- **Add Note from Clipboard** reads the server's system clipboard. If it has no text, Notes reads the pane's latest program copy through `clipboard_read`.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions, capturing the selection or clipboard ([dot.tools.clipboard](dot-sys.md#tools)), routing the store |
| `viewer.lua` | Rex | The Notes list and editor |
| `backend/rexbackend/notes.py` | Python ([backend](backend.md)) | Reads and updates `notes.json` under an `fcntl.flock` lock, with atomic writes |
| `agent.lua` | Rex | Plain tables for the agent actions |

## Storage

**Home** uses `$XDG_DATA_HOME/rex/notes.json`, with `~/.local/share/rex/notes.json` as the default. The backend resolves that path on the machine that stores the notes. Quick capture and agent actions use Home. A Tasks master configured through `tasks.master` in `~/.dotfiles/config.yaml`, `REX_TASKS_MASTER` or discovery shares Home across hosts.

**Folder** uses `.rex/notes.json` relative to the work pane’s current directory. Each subdirectory has its own list. Browsing creates no files. The first save creates the directory and file with private permissions. Writes lock the directory to avoid leaving a lock file in the checkout.

An edit names the text it started from, and a delete names the text that was shown. When the note says something else by now, the backend refuses and nothing changes. Every edit and delete can be repeated after a lost reply. An edit also names up to eight texts that the same draft sent without hearing back. The viewer gives a new note its ID before the first save, so a repeat finds the same note. A first save also names the revision of the file it saw. If it arrives after that note was stored and deleted, it is refused. The viewer repeats a refused first save by itself only when no earlier save of that note is in doubt. Otherwise it keeps the draft and asks you to save again. The revision is the file's number, time and size, so on a disk that keeps whole seconds a store and a delete within one second can go unnoticed.

A save runs in the background. What you type meanwhile stays unsaved. **Esc** closes the pane when the save has ended, and the draft stays open if it fails. When a read fails, the last notes stay with the error. A list without notes says so only when every section was read.

When the connection breaks during a save or a delete, nobody knows whether it was done. Notes never sends it again by itself. It reads the notes and says what became of it, or keeps **Couldn't confirm** on screen until a read succeeds.

Folder and Home appear under separate headings in one scrolling list. Empty sections stay hidden. When both are empty, the list shows a single hint with both creation shortcuts. Use the arrow keys or click a note to select it. Filtering and search cover both sections. A directory change refreshes Folder and leaves Home in place. Every editor keeps the location where it opened.

**Ctrl+H** opens a new Home draft. **Ctrl+R** opens a draft for the current work directory. Folder is unavailable for `/` or an unknown work directory. Both shortcuts appear in **Actions**, alongside **Refresh**. Inside source search, **Ctrl+R** reads both sections again, and open results follow them.

New and existing notes use the same editor pane. Its header shows the destination. **Enter** moves from the title into the body. **F2** saves in place and updates the pane title. **Esc** saves and closes. Closing an empty draft leaves storage untouched.

## Git visibility

Notes checks the index and ignore rules for the exact path before the first save and on refresh. **Versioned** means the file is in the index. **Not versioned** means the file is untracked and eligible to be added. **Ignored** means Git excludes the file. **Outside Git** means the directory is outside a checkout. **Unknown** means the check failed or Git is unavailable.

Notes leaves Git settings alone. To keep untracked folder notes local, add the appropriate path to the repository’s `.git/info/exclude`. A file already tracked by Git stays tracked even if an ignore rule matches.

## Placement

| Work pane | Home | Folder |
|---|---|---|
| Local | Local or Tasks master | Work pane directory |
| Rex host | Rex host or Tasks master | Directory on the Rex host |
| Plain SSH | Viewer host or Tasks master | SSH host when the shell reports its directory |

SSH targets need `python3`. The [backend](backend.md) is shipped once per version and cached there.
