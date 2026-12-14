# Browser

Opens web pages in [Terminal Browser](https://terminal-browser.sh/) beside the pane. **Ctrl+Space B** shows or hides this tab's browser and **Ctrl+Space U** opens the URL picker, with pinned and recent addresses.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions, keeping the browser pane attached to its tab (minimise and restore) |
| `viewer.lua` | Rex | The URL picker, opening tabs through `terminal-browser`, port forwards for SSH panes |
| `backend/rexbackend/browser.py` | Python [backend](backend.md) | Address history in SQLite (`$XDG_STATE_HOME/rex/browser.sqlite3`) |

## Placement

```mermaid
flowchart LR
  v["viewer.lua (picker)"] -->|"python3 backend browser &lt;op&gt;"| h[("browser.sqlite3")]
  v -->|"terminal-browser new-tab"| tb["Terminal Browser"]
  v -->|"plain ssh pane: ui.host.forward (ssh -O forward)"| fw["localhost:port on the SSH host"]
```

| Placement | Picker runs | Browser runs | localhost means |
|---|---|---|---|
| Local | here | here | this machine |
| Rex host | there | there (the backend arrives in the bundle) | that host |
| Plain SSH | here | here | the SSH host, through a forward on the pane's own connection, cancelled when no tab shows it |

## History store

The address history is the `browser` module of the [Python backend](backend.md), run through `dot.backend` where the picker runs. History stays local to the machine whose browser is used.
