# Notes

Quick capture shared by every pane. **Ctrl+Space Enter** saves the selected terminal text, **Ctrl+Space N** opens the list, and the palette has "add a note" and "from clipboard" actions. Agents use `notes_add`, `notes_list` and `notes_read`.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions, capturing the selection or clipboard ([dot.tools.clipboard](dot-sys.md#tools)), routing the store |
| `viewer.lua` | Rex | The Notes list and editor |
| `backend/rexbackend/notes.py` | Python ([backend](backend.md)) | Reads and updates `notes.json` under an `fcntl.flock` lock, with atomic writes |
| `agent.lua` | Rex | Plain tables for the agent actions |

## Data

`$XDG_DATA_HOME/rex/notes.json` (default `~/.local/share/rex/notes.json`) on the machine that owns the store. When a Tasks master is known (from `task-boards.json`, `REX_TASKS_MASTER` or discovery), Notes uses the master's store, so every host shares one list.

## Placement

```mermaid
flowchart LR
  i["init.lua / viewer.lua<br/>dot.backend.run"] -->|"no master: python3 backend notes &lt;path&gt; &lt;op&gt;"| local[("notes.json here")]
  i -->|"master known: ssh master python3 -c boot &lt;sha&gt; notes default &lt;op&gt;"| master[("notes.json on the master")]
```

| Placement | Viewer runs | Store runs |
|---|---|---|
| Local | here | here, or on the master over SSH |
| Rex host | there | there, or on the master over SSH |
| Plain SSH | here | here, or on the master (the pane's host does not matter) |

The master needs only `python3`. The backend blob is shipped once per version and cached there ([Backend](backend.md)).
