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

**Home** uses `$XDG_DATA_HOME/rex/notes.json`, with `~/.local/share/rex/notes.json` as the default. The backend resolves that path on the machine that stores the notes. Quick capture and agent actions use Home. A Tasks master configured through `task-boards.json`, `REX_TASKS_MASTER` or discovery shares Home across hosts.

**Folder** uses `.rex/notes.json` relative to the work pane’s current directory. Each subdirectory has its own list. Browsing creates no files. The first save creates the directory and file with private permissions. Writes lock the directory to avoid leaving a lock file in the checkout.

Use **Tab**, **Shift+Tab** or click a section. Opening Notes selects Folder when the work pane reports a usable directory. It selects Home for an unknown directory or `/`. The Folder list follows the work pane. Every editor keeps the location where it opened.

## Git visibility

Notes checks the index and ignore rules for the exact path before the first save and on refresh. **Ignored** appears in green, **Not ignored** in amber and **Tracked** in red. **Outside Git** means the directory is outside a checkout. **Unknown** means the check failed or Git is unavailable.

Notes leaves Git settings alone. To keep untracked folder notes local, add the appropriate path to the repository’s `.git/info/exclude`. A file already tracked by Git stays tracked even if an ignore rule matches.

## Placement

| Work pane | Home | Folder |
|---|---|---|
| Local | Local or Tasks master | Work pane directory |
| Rex host | Rex host or Tasks master | Directory on the Rex host |
| Plain SSH | Viewer host or Tasks master | SSH host when the shell reports its directory |

SSH targets need `python3`. The [backend](backend.md) is shipped once per version and cached there.
